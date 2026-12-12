import GabrielNet
import GabrielTestSupport
import Foundation
import Testing

/// Plain HTTP test server for the Swift API.
final class Server: Sendable {
    nonisolated(unsafe) let raw: OpaquePointer
    init() { raw = ts_server_start(nil, nil) }
    deinit { ts_server_stop(raw) }
    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(ts_server_port(raw))\(path)")! }
    /// Connections the server has accepted.
    var connections: UInt32 { ts_server_connections(raw) }
}

/// Polls until the condition holds or the time is up. The limit is generous: it only
/// matters when the test fails, and a busy CI machine can stall for several seconds.
func eventually(_ seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@Suite struct HTTPClientTests {
    let server = Server()
    let client = Gabriel()

    @Test func dataReturnsBodyResponseAndMetrics() async throws {
        let result = try await client.data(for: Gabriel.Request(url: server.url("/get")))
        #expect(result.status == 200)
        #expect(String(decoding: result.body, as: UTF8.self) == "GET /get")
        #expect(result.httpVersion == 11)
        #expect(result.url == server.url("/get"))
        #expect(result.metrics.total > 0)
    }

    @Test func postSendsBodyAndHeaders() async throws {
        var request = Gabriel.Request(method: "POST", url: server.url("/echo"), body: Data("ping".utf8))
        request.headers = [Gabriel.Header(name: "Content-Type", value: "text/x-test")]
        let result = try await client.data(for: request)
        #expect(result.body == Data("ping".utf8))
        #expect(result.value(forHeader: "content-type") == "text/x-test")
    }

    @Test func responseHeadersAreCaseInsensitive() async throws {
        let result = try await client.data(for: Gabriel.Request(url: server.url("/headers-out")))
        #expect(result.value(forHeader: "x-custom") == "hello")
        #expect(result.values(forHeader: "X-MULTI") == ["a", "b"])
    }

    @Test func httpErrorsAreResponses() async throws {
        let result = try await client.data(for: Gabriel.Request(url: server.url("/status/404")))
        #expect(result.status == 404)
    }

    @Test func timeoutThrowsNetworkError() async {
        var request = Gabriel.Request(url: server.url("/hang"))
        request.timeout = 0.2
        await #expect(throws: Gabriel.Error.self) { try await client.data(for: request) }
        do {
            _ = try await client.data(for: request)
        } catch let error as Gabriel.Error {
            #expect(error.kind == .timeout)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func connectionErrorIsReported() async {
        var url = URL(string: "http://127.0.0.1/")!
        do { url = Server().url("/get") }
        do {
            _ = try await client.data(for: Gabriel.Request(url: url))
            Issue.record("expected an error")
        } catch let error as Gabriel.Error {
            #expect(error.kind == .connect)
            #expect(!error.message.isEmpty)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func taskCancellationCancelsTheRequest() async {
        // /hang never answers, so only the cancel can end the request before its 60 s timeout
        let request = Gabriel.Request(url: server.url("/hang"))
        let task = Task { try await client.data(for: request) }
        #expect(await eventually { server.connections == 1 })   // the request is under way
        let started = Date()
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(Date().timeIntervalSince(started) < 20)
    }

    @Test func alreadyCancelledTaskThrowsImmediately() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.data(for: Gabriel.Request(url: server.url("/delay/5000")))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func streamYieldsChunksAsTheyArrive() async throws {
        let (response, body) = try await client.stream(for: Gabriel.Request(url: server.url("/stream/4")))
        #expect(response.status == 200)
        var chunks: [String] = []
        for try await chunk in body { chunks.append(String(decoding: chunk, as: UTF8.self)) }
        #expect(chunks.joined() == "chunk-0\nchunk-1\nchunk-2\nchunk-3\n")
        #expect(chunks.count >= 2)
    }

    @Test func streamFollowsARedirectToAnotherOrigin() async throws {
        let other = Server()
        let request = Gabriel.Request(url: server.url("/redirect-to?\(other.url("/stream/3"))"))
        let (response, body) = try await client.stream(for: request)
        #expect(response.status == 200)
        #expect(response.url == other.url("/stream/3"))
        var text = ""
        for try await chunk in body { text += String(decoding: chunk, as: UTF8.self) }
        #expect(text == "chunk-0\nchunk-1\nchunk-2\n")
    }

    @Test func streamKeepsATemporaryClientAlive() async throws {
        // nothing else holds the client: before the fix its release cancelled the body
        let (_, body) = try await Gabriel().stream(for: Gabriel.Request(url: server.url("/stream/5")))
        var text = ""
        for try await chunk in body { text += String(decoding: chunk, as: UTF8.self) }
        #expect(text == (0..<5).map { "chunk-\($0)\n" }.joined())
    }

    @Test func stoppingStreamIterationCancelsTheTransfer() async throws {
        let (_, body) = try await client.stream(for: Gabriel.Request(url: server.url("/stream/2000")))
        let started = Date()
        for try await _ in body { break }
        // 2000 chunks would take 60 s; leaving the loop must not wait for them
        #expect(Date().timeIntervalSince(started) < 20)
    }

    @Test(arguments: [0, 1, 16384, 16385, 300000])
    func bufferedBodyIsByteExact(size: Int) async throws {
        // 300000 bytes arrive in many chunks from curl, each appended straight to the body
        let response = try await client.data(for: Gabriel.Request(url: server.url("/bytes/\(size)")))
        #expect(response.status == 200)
        #expect(response.body == pattern(size))
    }

    @Test func concurrentRequestsWithTaskGroup() async throws {
        let paths = (0..<20).map { "/bytes/\(100 + $0)" }
        let sizes = try await withThrowingTaskGroup(of: Int.self) { group in
            for path in paths { group.addTask { try await client.data(for: Gabriel.Request(url: server.url(path))).body.count } }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(sizes.sorted() == (0..<20).map { 100 + $0 })
    }

    // a NUL would cut the C string short; other control characters but tab are refused by the C core
    @Test(arguments: [("X-Search", "a\r\nX-Admin: yes"), ("X-Search", "a\u{0B}b"), ("X-Search", "a\u{7F}"),
                      ("X-Search", "a\0X-Admin: yes"), ("X-Search\0X", "a")])
    func headerInjectionIsRefused(name: String, value: String) async throws {
        let api = Gabriel(baseURL: server.url("/"))
        await #expect { try await api.get("headers", headers: [name: value]) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
    }

    @Test(arguments: ["Content-Length", "Transfer-Encoding", "host"])
    func blankFramingAndHostHeadersAreRefused(name: String) async throws {
        let api = Gabriel(baseURL: server.url("/"))
        for value in ["", " \t"] {
            await #expect { try await api.post("post", body: .data(Data("x".utf8)), headers: [name: value]) } throws: {
                ($0 as? Gabriel.Error)?.kind == .invalidArgument
            }
        }
        await #expect { try await api.webSocket("ws", headers: [name: ""]) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
    }

    @Test func methodWithNULIsRefused() async throws {
        await #expect { try await client.data(for: Gabriel.Request(method: "GET\0 /x", url: server.url("/get"))) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
    }

    @Test(arguments: ["ua\r\nX-Injected: yes", "ua\0X", "ua\u{7F}"])
    func userAgentWithControlCharactersIsRefused(agent: String) async throws {
        let api = Gabriel(baseURL: server.url("/")) { $0.userAgent = agent }
        await #expect { try await api.get("headers") } throws: { ($0 as? Gabriel.Error)?.kind == .invalidArgument }
        await #expect { try await api.webSocket("ws") } throws: { ($0 as? Gabriel.Error)?.kind == .invalidArgument }
    }

    @Test func stubTransportRefusesWhatTheNetworkRefuses() async throws {
        let seen = Recorder()
        let stub: Gabriel.Transport = { request in seen.add(request); return Gabriel.Response() }
        let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) { $0.transport = stub }
        let invalid: @Sendable (any Swift.Error) -> Bool = { ($0 as? Gabriel.Error)?.kind == .invalidArgument }
        await #expect(performing: { try await api.get("x", headers: ["X-A": "a\r\nX-B: 1"]) }, throws: invalid)
        await #expect(performing: { try await api.get("x", headers: ["X A": "a"]) }, throws: invalid)
        await #expect(performing: { try await api.get("x", headers: ["X-A": "a\0b"]) }, throws: invalid)
        await #expect(performing: { try await api.send("GE T", "x") }, throws: invalid)
        let agent = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
            $0.userAgent = "ua\nX-B: 1"
            $0.transport = stub
        }
        await #expect(performing: { try await agent.get("x") }, throws: invalid)
        #expect(seen.requests.isEmpty)
        _ = try await api.get("x", headers: ["X-Tab": "a\tb", "X-Empty": ""])
        #expect(seen.requests.count == 1)
    }

    @Test func clientCanBeReleasedWhileIdle() async throws {
        var local: Gabriel? = Gabriel()
        _ = try await local!.data(for: Gabriel.Request(url: server.url("/get")))
        local = nil
        #expect(local == nil)
    }

    @Test func versionIsExposed() {
        #expect(Gabriel.version.contains("libcurl/"))
    }
}
