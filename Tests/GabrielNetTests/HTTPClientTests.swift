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
}

@Suite struct HTTPClientTests {
    let server = Server()
    let client = HTTPClient()

    @Test func dataReturnsBodyResponseAndMetrics() async throws {
        let result = try await client.data(for: HTTPRequest(url: server.url("/get")))
        #expect(result.response.status == 200)
        #expect(String(decoding: result.body, as: UTF8.self) == "GET /get")
        #expect(result.response.httpVersion == 11)
        #expect(result.response.url == server.url("/get"))
        #expect(result.metrics.total > 0)
    }

    @Test func postSendsBodyAndHeaders() async throws {
        var request = HTTPRequest(method: "POST", url: server.url("/echo"), body: Data("ping".utf8))
        request.headers = [HTTPHeader(name: "Content-Type", value: "text/x-test")]
        let result = try await client.data(for: request)
        #expect(result.body == Data("ping".utf8))
        #expect(result.response.value(forHeader: "content-type") == "text/x-test")
    }

    @Test func responseHeadersAreCaseInsensitive() async throws {
        let result = try await client.data(for: HTTPRequest(url: server.url("/headers-out")))
        #expect(result.response.value(forHeader: "x-custom") == "hello")
        #expect(result.response.values(forHeader: "X-MULTI") == ["a", "b"])
    }

    @Test func httpErrorsAreResponses() async throws {
        let result = try await client.data(for: HTTPRequest(url: server.url("/status/404")))
        #expect(result.response.status == 404)
    }

    @Test func timeoutThrowsNetworkError() async {
        var request = HTTPRequest(url: server.url("/delay/3000"))
        request.timeout = 0.2
        await #expect(throws: NetworkError.self) { try await client.data(for: request) }
        do {
            _ = try await client.data(for: request)
        } catch let error as NetworkError {
            #expect(error.code == .timeout)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func connectionErrorIsReported() async {
        var url = URL(string: "http://127.0.0.1/")!
        do { url = Server().url("/get") }
        do {
            _ = try await client.data(for: HTTPRequest(url: url))
            Issue.record("expected an error")
        } catch let error as NetworkError {
            #expect(error.code == .connect)
            #expect(!error.message.isEmpty)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func taskCancellationCancelsTheRequest() async {
        let request = HTTPRequest(url: server.url("/delay/5000"))
        let started = Date()
        let task = Task { try await client.data(for: request) }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test func alreadyCancelledTaskThrowsImmediately() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.data(for: HTTPRequest(url: server.url("/delay/5000")))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func streamYieldsChunksAsTheyArrive() async throws {
        let (response, body) = try await client.stream(for: HTTPRequest(url: server.url("/stream/4")))
        #expect(response.status == 200)
        var chunks: [String] = []
        for try await chunk in body { chunks.append(String(decoding: chunk, as: UTF8.self)) }
        #expect(chunks.joined() == "chunk-0\nchunk-1\nchunk-2\nchunk-3\n")
        #expect(chunks.count >= 2)
    }

    @Test func stoppingStreamIterationCancelsTheTransfer() async throws {
        let (_, body) = try await client.stream(for: HTTPRequest(url: server.url("/stream/200")))
        let started = Date()
        for try await _ in body { break }
        // 200 chunks would take 6 s; leaving the loop must not wait for them
        #expect(Date().timeIntervalSince(started) < 1)
    }

    @Test func concurrentRequestsWithTaskGroup() async throws {
        let paths = (0..<20).map { "/bytes/\(100 + $0)" }
        let sizes = try await withThrowingTaskGroup(of: Int.self) { group in
            for path in paths { group.addTask { try await client.data(for: HTTPRequest(url: server.url(path))).body.count } }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(sizes.sorted() == (0..<20).map { 100 + $0 })
    }

    @Test func clientCanBeReleasedWhileIdle() async throws {
        var local: HTTPClient? = HTTPClient()
        _ = try await local!.data(for: HTTPRequest(url: server.url("/get")))
        local = nil
        #expect(local == nil)
    }

    @Test func versionIsExposed() {
        #expect(HTTPClient.version.contains("libcurl/"))
    }
}
