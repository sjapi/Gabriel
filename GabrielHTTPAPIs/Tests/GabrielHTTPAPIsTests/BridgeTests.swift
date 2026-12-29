import AsyncStreaming
import BasicContainers
import Foundation
@testable import GabrielHTTPAPIs
import GabrielNet
import HTTPClientConformance
import HTTPTypes
import NetworkTypes
import Synchronization
import Testing

/// How GabrielHTTPClient maps the proposal's API onto the C client: cancellation, an early
/// end of reading, backpressure, errors, and a request body sent again. Every test also
/// checks that no request is left running.
@Suite struct BridgeTests {

    @available(anyAppleOS 27.0, *)
    private func request(_ port: Int, _ path: String, method: HTTPRequest.Method = .get) -> HTTPRequest {
        HTTPRequest(method: method, scheme: "http", authority: "127.0.0.1:\(port)", path: path)
    }

    /// Requests of `client` started and not completed yet.
    @available(anyAppleOS 27.0, *)
    private func running(_ client: GabrielHTTPClient) -> Int { client.engine.live.load(ordering: .relaxed) }

    @available(anyAppleOS 27.0, *)
    @Test func cancellingTheTaskEndsTheRequest() async throws {
        let client = GabrielHTTPClient()
        try await withTestHTTPServer { port in
            let task = Task { [client] in
                var client = client
                try await client.perform(request: request(port, "/stall")) { _, _ in }
            }
            try await Task.sleep(for: .milliseconds(100))
            let start = ContinuousClock.now
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(ContinuousClock.now - start < .seconds(1))
        }
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func cancellingWhileReadingEndsTheRead() async throws {
        let client = GabrielHTTPClient()
        try await withTestHTTPServer { port in
            let reading = AsyncStream<Void>.makeStream()
            let task = Task { [client] in
                var client = client
                try await client.perform(request: request(port, "/stall_body")) { response, reader in
                    var reader = reader
                    try await reader.read { buffer, _ in buffer.removeAll() }   // the 1000 bytes sent
                    reading.continuation.yield()
                    _ = try await reader.read { _, _ in Issue.record("read past the bytes sent") }
                }
            }
            await reading.stream.first { true }
            task.cancel()
            // the reader's error, as the handler let it through
            await #expect { try await task.value } throws: { error in
                guard case .first(let inner)? = error as? EitherError<any Error, Never> else { return false }
                return inner is CancellationError
            }
        }
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func leavingTheHandlerEarlyCancelsTheRest() async throws {
        var client = GabrielHTTPClient()
        try await withTestHTTPServer { port in
            let first = try await client.perform(request: request(port, "/1mb_body")) { response, reader in
                var reader = reader
                return try await reader.read { buffer, _ in
                    defer { buffer.removeAll() }
                    return buffer.count
                }
            }
            #expect(first > 0 && first < 1_000_000)
            #expect(running(client) == 0)
            // the client goes on working
            let status = try await client.perform(request: request(port, "/200")) { response, _ in response.status }
            #expect(status == .ok)
        }
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func slowReaderPausesTheResponse() async throws {
        var client = GabrielHTTPClient()
        try await withTestHTTPServer { port in
            let reads = try await client.perform(request: request(port, "/1mb_body")) { response, reader in
                var reader = reader
                var reads: [Int] = []
                var end = false
                try await Task.sleep(for: .milliseconds(300))   // the network outruns the reader
                while !end {
                    try await reader.read { buffer, final in
                        reads.append(buffer.count)
                        buffer.removeAll()
                        end = final != nil
                    }
                }
                return reads
            }
            #expect(reads.reduce(0, +) == 1_000_000)
            // what waits for the reader stays near the high-water mark
            #expect(reads.max()! < Transfer.highWater + 128 << 10, "\(reads)")
        }
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func errorsAreGabrielErrors() async throws {
        let client = GabrielHTTPClient()
        func kind(_ request: HTTPRequest, _ options: GabrielHTTPClient.RequestOptions? = nil) async -> Gabriel.Error.Kind? {
            var client = client
            do {
                try await client.perform(request: request, options: options ?? client.defaultRequestOptions) { _, _ in }
                return nil
            } catch {
                return (error as? Gabriel.Error)?.kind
            }
        }
        try await withTestHTTPServer { port in
            #expect(await kind(request(port, "/redirect_ping")) == .tooManyRedirects)
            var quick = client.defaultRequestOptions
            quick.timeout = .milliseconds(200)
            #expect(await kind(request(port, "/stall"), quick) == .timeout)
            var tls = client.defaultRequestOptions
            tls.minimumTLSVersion = .v1_3
            tls.maximumTLSVersion = .v1_2
            #expect(await kind(request(port, "/200"), tls) == .invalidArgument)
        }
        #expect(await kind(HTTPRequest(method: .get, scheme: "ftp", authority: "127.0.0.1", path: "/")) == .invalidArgument)
        #expect(await kind(request(1, "/")) == .connect)
        for path in ["@127.0.0.1/", "*", "", "?query"] {   // the first would change the host
            #expect(await kind(request(1, path)) == .invalidArgument, "\(path)")
        }
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func timeoutsAtTheirLimits() async throws {
        func standard(_ timeout: TimeInterval) -> Duration? {
            var configuration = Gabriel.Configuration()
            configuration.timeout = timeout
            return GabrielHTTPClient(configuration: configuration).defaultRequestOptions.timeout
        }
        #expect(standard(2.5) == .seconds(2.5))
        for none in [0, .infinity, .greatestFiniteMagnitude, .nan] { #expect(standard(none) == nil, "\(none)") }

        let client = GabrielHTTPClient()
        func kind(_ port: Int, _ path: String, _ timeout: Duration) async -> Gabriel.Error.Kind? {
            var client = client
            var options = client.defaultRequestOptions
            options.timeout = timeout
            do {
                try await client.perform(request: request(port, path), options: options) { _, _ in }
                return nil
            } catch {
                return (error as? Gabriel.Error)?.kind
            }
        }
        try await withTestHTTPServer { port in
            #expect(await kind(port, "/200", .zero) == .invalidArgument)
            #expect(await kind(port, "/200", .seconds(-1)) == .invalidArgument)
            #expect(await kind(port, "/stall", .microseconds(1)) == .timeout)   // not "no limit"
            #expect(await kind(port, "/200", .seconds(Int64.max)) == nil)
        }
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func redirectsCanBeReturned() async throws {
        var client = GabrielHTTPClient()
        try await withTestHTTPServer { port in
            var options = client.defaultRequestOptions
            options.maximumRedirects = 0
            let response = try await client.perform(request: request(port, "/301"), options: options) { response, _ in response }
            #expect(response.status == .movedPermanently && response.headerFields[.location] == "/request")
        }
    }

    @available(anyAppleOS 27.0, *)
    @Test func restartableBodyIsProducedAgainAfterA307() async throws {
        let client = GabrielHTTPClient()
        let runs = Atomic(0)
        let echo = try await send(to: "/307", client: client, body: .restartable { writer in
            runs.add(1, ordering: .relaxed)
            var writer = writer
            for piece in ["hello ", "again"] {
                var buffer = UniqueArray<UInt8>(copying: piece.utf8)
                try await writer.write(buffer: &buffer)
            }
            try await writer.finish(trailer: [HTTPField.Name("X-Sum")!: "1"])
        })
        #expect(String(decoding: echo.body, as: UTF8.self) == "hello again" && echo.trailers == "X-Sum: 1")
        #expect(runs.load(ordering: .relaxed) == 2)
        #expect(running(client) == 0)
    }

    /// The producer of the first attempt waits for something of its own when the 307 comes.
    @available(anyAppleOS 27.0, *)
    @Test func aWaitingProducerIsCancelledWhenTheBodyIsSentAgain() async throws {
        let client = GabrielHTTPClient()
        let server = EchoServer()
        let runs = Atomic(0), cancelled = Atomic(false)
        let start = ContinuousClock.now
        let echo = try await send(to: "/early-307", of: server, client: client, body: .restartable { writer in
            let first = runs.add(1, ordering: .relaxed).newValue == 1
            var writer = writer
            var buffer = UniqueArray<UInt8>(copying: "hello".utf8)
            try await writer.write(buffer: &buffer)
            if first {
                server.answer.signal()
                do { try await Task.sleep(for: .seconds(30)) } catch {
                    cancelled.store(true, ordering: .relaxed)
                    throw error
                }
            }
            try await writer.finish(trailer: nil)
        })
        #expect(String(decoding: echo.body, as: UTF8.self) == "hello")
        #expect(runs.load(ordering: .relaxed) == 2 && cancelled.load(ordering: .relaxed))
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(running(client) == 0)
    }

    /// The handler reads to the end of the response while the producer waits.
    @available(anyAppleOS 27.0, *)
    @Test func aCompleteResponseEndsTheRequestBeforeItsBody() async throws {
        let client = GabrielHTTPClient()
        let start = ContinuousClock.now
        let early = try await send(to: "/early-200", client: client, body: .restartable { _ in
            try await Task.sleep(for: .seconds(30))
        })
        #expect(String(decoding: early.body, as: UTF8.self) == "early")
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    /// Curl sends a body again only from its start (stream_seek is called with 0 alone).
    @Test func seekableBodyIsProducedAgainFromTheStart() async throws {
        let client = GabrielHTTPClient()
        let offsets = Mutex<[Int64]>([])
        let data = [UInt8](repeating: UInt8(ascii: "x"), count: 100_000)
        let echo = try await send(to: "/307", client: client, body: .seekable(knownLength: Int64(data.count)) { offset, writer in
            offsets.withLock { $0.append(offset) }
            var buffer = UniqueArray<UInt8>(copying: data.dropFirst(Int(offset)))
            try await writer.finish(buffer: &buffer, finalElement: nil)
        })
        #expect(echo.body == data)
        #expect(offsets.withLock { $0 } == [0, 0])
    }

    @available(anyAppleOS 27.0, *)
    @Test func largeBodyIsWrittenPieceByPiece() async throws {
        let client = GabrielHTTPClient()
        let piece = (0..<(64 << 10)).map { UInt8(truncatingIfNeeded: $0 * 31) }
        let echo = try await send(to: "/echo", client: client, body: .restartable { writer in
            var writer = writer
            for _ in 0..<64 {
                var buffer = UniqueArray<UInt8>(copying: piece)
                try await writer.write(buffer: &buffer)
            }
            try await writer.finish(trailer: nil)
        })
        #expect(echo.body == Array([[UInt8]](repeating: piece, count: 64).joined()))
    }

    @available(anyAppleOS 27.0, *)
    @Test func bodyOfKnownLengthZeroIsEmptyWithoutRunningTheProducer() async throws {
        let client = GabrielHTTPClient()
        let runs = Atomic(0)
        let echo = try await send(to: "/echo", client: client, body: .restartable(knownLength: 0) { writer in
            runs.add(1, ordering: .relaxed)
            try await writer.finish(trailer: nil)
        })
        #expect(echo.body.isEmpty && runs.load(ordering: .relaxed) == 0)
    }

    /// All bytes of knownLength are out, so the server may have answered already.
    @available(anyAppleOS 27.0, *)
    @Test func aWholeBodyNeedsNoFinish() async throws {
        let client = GabrielHTTPClient()
        let echo = try await send(to: "/echo", client: client, body: .restartable(knownLength: 2) { writer in
            var writer = writer
            var buffer = UniqueArray<UInt8>(copying: "ok".utf8)
            try await writer.write(buffer: &buffer)
        })
        #expect(String(decoding: echo.body, as: UTF8.self) == "ok")
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func headersThatContradictTheBodyAreRefused() async throws {
        let client = GabrielHTTPClient()
        func sends(_ name: HTTPField.Name, _ value: String, known: Int64?) async throws -> Bool {
            do {
                let echo = try await send(to: "/echo", client: client, headers: [name: value], body: .restartable(knownLength: known) { writer in
                    var buffer = UniqueArray<UInt8>(copying: "hello".utf8)
                    try await writer.finish(buffer: &buffer, finalElement: nil)
                })
                #expect(String(decoding: echo.body, as: UTF8.self) == (known == 0 ? "" : "hello"))
                return true
            } catch let error as Gabriel.Error where error.kind == .invalidArgument {
                return false
            }
        }
        #expect(try await sends(.contentLength, "5", known: 5))
        #expect(try await sends(.contentLength, "0", known: 0))
        #expect(try await !sends(.contentLength, "3", known: 5))
        #expect(try await !sends(.contentLength, "5", known: nil))
        #expect(try await !sends(.contentLength, "5", known: 0))
        #expect(try await !sends(.transferEncoding, "chunked", known: nil))
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func bodyErrorsEndTheRequest() async throws {
        let client = GabrielHTTPClient()
        struct Broken: Error {}
        await #expect(throws: Broken.self) {
            _ = try await send(to: "/echo", client: client, body: .restartable { writer in
                var writer = writer
                var buffer = UniqueArray<UInt8>(copying: "partial".utf8)
                try await writer.write(buffer: &buffer)
                throw Broken()
            })
        }
        let mistakes: [HTTPClientRequestBody<GabrielHTTPClient.Writer>] = [
            .restartable { _ in },   // returned without finishing
            .restartable(knownLength: 10) { writer in   // shorter than knownLength
                var buffer = UniqueArray<UInt8>(copying: "short".utf8)
                try await writer.finish(buffer: &buffer, finalElement: nil)
            },
            .restartable(knownLength: 2) { writer in   // longer
                var buffer = UniqueArray<UInt8>(copying: "long".utf8)
                try await writer.finish(buffer: &buffer, finalElement: nil)
            },
            .restartable(knownLength: 2) { writer in   // trailers need an unknown length
                var buffer = UniqueArray<UInt8>(copying: "ok".utf8)
                try await writer.finish(buffer: &buffer, finalElement: [HTTPField.Name("X-Sum")!: "1"])
            },
            .restartable(knownLength: -1) { writer in   // negative
                try await writer.finish(trailer: nil)
            },
        ]
        for body in mistakes {
            await #expect { _ = try await send(to: "/echo", client: client, body: body) } throws: {
                ($0 as? Gabriel.Error)?.kind == .invalidArgument
            }
        }
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func aWriteTheClientRefusesWaitsForCurl() async throws {
        let client = GabrielHTTPClient()
        let server = EchoServer()
        let transfer = Transfer(client.engine)
        let url = "http://127.0.0.1:\(server.port)/echo"
        _ = try transfer.start(HTTPRequest(method: .post, scheme: "http", authority: "127.0.0.1:\(server.port)", path: "/echo"),
                               url: url, body: .restartable { _ in }, options: client.defaultRequestOptions)
        let first = try #require(await transfer.nextStart())
        // Past the bytes written, so the C client refuses it, as it does a write that comes
        // after curl dropped the body to send it again and before the on_body_wanted that says so.
        let done = Atomic(false)
        let write = Task {
            defer { done.store(true, ordering: .relaxed) }
            try await transfer.write([1], at: 5, generation: first.generation)
        }
        // Refused, the write waits for on_body_wanted: one that threw at once is done by now.
        try await Task.sleep(for: .milliseconds(200))
        guard !done.load(ordering: .relaxed) else {
            Issue.record("the refused write did not wait for on_body_wanted")
            transfer.cancel()
            await transfer.completion()
            return
        }
        while !done.load(ordering: .relaxed) {
            transfer.wanted(0)   // as on_body_wanted asks for the body again
            try await Task.sleep(for: .milliseconds(10))
        }
        await #expect(throws: Transfer.Stopped.self) { try await write.value }
        #expect(await transfer.nextStart()?.generation == first.generation + 1)
        transfer.cancel()
        await transfer.completion()
        #expect(running(client) == 0)
    }

    @available(anyAppleOS 27.0, *)
    @Test func aServerThatDropsTheUploadIsASendOrReceiveError() async throws {
        let client = GabrielHTTPClient()
        let piece = [UInt8](repeating: 7, count: 64 << 10)
        await #expect {
            _ = try await send(to: "/drop", client: client, body: .restartable { writer in
                var writer = writer
                for _ in 0..<1024 {   // 64 MiB, far more than the socket buffers hold
                    var buffer = UniqueArray<UInt8>(copying: piece)
                    try await writer.write(buffer: &buffer)
                }
                try await writer.finish(trailer: nil)
            })
        } throws: { error in
            [.send, .receive].contains((error as? Gabriel.Error)?.kind)
        }
        #expect(running(client) == 0)
    }

    /// Sends `body` to an EchoServer path and returns what /echo answers.
    @available(anyAppleOS 27.0, *)
    private func send(to path: String, of server: EchoServer = EchoServer(), client: GabrielHTTPClient, headers: HTTPFields = [:],
                      body: HTTPClientRequestBody<GabrielHTTPClient.Writer>) async throws -> (body: [UInt8], trailers: String) {
        let request = HTTPRequest(method: .post, scheme: "http", authority: "127.0.0.1:\(server.port)", path: path,
                                  headerFields: headers)
        return try await client.perform(request: request, body: body, options: client.defaultRequestOptions) { response, reader in
            #expect(response.status == .ok)
            var array = UniqueArray<UInt8>(minimumCapacity: 8 << 20)
            _ = try await reader.collect(into: &array)
            return (array.span.withUnsafeBufferPointer { Array($0) }, response.headerFields[HTTPField.Name("X-Trailers")!] ?? "")
        }
    }
}
