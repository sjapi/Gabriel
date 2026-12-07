import CGabriel
import Foundation
import GabrielNet
import Testing

/// HTTP/2 behaviour on one connection, as mature clients (curl, Go, OkHttp,
/// AsyncHTTPClient) test it.
@Suite(.serialized) struct HTTP2BehaviorTests {
    let server = TestServer(tls: true, http2: true)
    let ca = Resources.path("test-ca.pem")

    // MARK: multiplexing

    @Test func slowStreamDoesNotHoldUpTheOthers() {
        let client = Client(caFile: ca)
        let slow = client.start(server.url("/hang"))   // never answers
        usleep(100_000)
        let fast = (0..<5).map { _ in client.start(server.url("/get")) }
        for r in fast {
            #expect(r.wait(), "a fast stream waited for the slow one")
            #expect(r.error == GAB_OK && r.text == "GET /get")
        }
        #expect(slow.completions == 0)
        #expect(server.connections == 1)
        gab_client_cancel(client.raw, slow.task)
        #expect(slow.wait() && slow.error == GAB_ERR_CANCELLED)
    }

    // MARK: cancellation

    @Test func cancellingOneStreamLeavesTheOthersRunning() {
        let client = Client(caFile: ca)
        let others = (0..<5).map { _ in client.start(server.url("/delay/400")) }
        let victim = client.start(server.url("/hang"))
        usleep(100_000)
        #expect(gab_client_cancel(client.raw, victim.task))
        #expect(victim.wait() && victim.error == GAB_ERR_CANCELLED)
        for r in others { #expect(r.wait() && r.error == GAB_OK && r.text == "ok", "\(r.message)") }
        #expect(server.connections == 1)
    }

    @Test func connectionIsReusedAfterACancel() {
        let client = Client(caFile: ca)
        let victim = client.start(server.url("/hang"))
        usleep(100_000)
        gab_client_cancel(client.raw, victim.task)
        #expect(victim.wait() && victim.error == GAB_ERR_CANCELLED)
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK && next.text == "GET /get")
        #expect(next.metrics.reused_connection)
        #expect(server.connections == 1)
    }

    @Test func cancelledDownloadDoesNotStallTheConnection() {
        let client = Client(caFile: ca)
        // the body never ends, so the stream is still open, with data in flight, when it is cancelled
        let big = client.start(server.url("/h2/hold-body/20000000"), timeout: 30)
        let deadline = Date().addingTimeInterval(5)
        while big.chunks == 0 && Date() < deadline { usleep(1000) }
        #expect(gab_client_cancel(client.raw, big.task))
        #expect(big.wait() && big.error == GAB_ERR_CANCELLED)
        // the unread data of the cancelled stream must not use up the connection's window
        let next = client.fetch(server.url("/bytes/300000"))
        #expect(next.error == GAB_OK && next.body == pattern(300_000), "\(next.message)")
        #expect(next.metrics.reused_connection)
    }

    @Test func cancellingOneTaskLeavesItsSiblings() async throws {
        let ca = self.ca
        let api = Gabriel { $0.caFile = ca }
        let slow = Gabriel.Request(url: URL(string: server.url("/hang"))!)
        let quick = Gabriel.Request(url: URL(string: server.url("/delay/300"))!)
        let victim = Task { try await api.data(for: slow) }
        async let a = api.data(for: quick)
        async let b = api.data(for: quick)
        try await Task.sleep(for: .milliseconds(100))
        victim.cancel()
        await #expect(throws: CancellationError.self) { try await victim.value }
        let (ra, rb) = try await (a, b)
        #expect(ra.text == "ok" && rb.text == "ok")
        #expect(ra.httpVersion == 20)
        #expect(server.connections == 1)
    }

    // MARK: RST_STREAM and REFUSED_STREAM

    @Test func refusedStreamIsRetriedOnANewConnection() {
        let r = Client(caFile: ca).fetch(server.url("/h2/refuse/1/1"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.text == "attempt 2: ")
        #expect(server.hits(1) == 2)
        #expect(server.connections == 2)
    }

    @Test func refusedPostIsSentAgainWithItsBody() {
        // REFUSED_STREAM means the server did not process the request, so any method is safe to repeat
        let r = Client(caFile: ca).fetch(server.url("/h2/refuse/2/1"), method: "POST", body: Data("ping".utf8))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.text == "attempt 2: ping")
    }

    @Test func streamRefusedEveryTimeFailsAfterFiveRetries() {
        let r = Client(caFile: ca).fetch(server.url("/h2/refuse/3/63"))
        #expect(r.error == GAB_ERR_RECEIVE, "\(r.message)")
        #expect(r.events == ["complete"])
        #expect(server.hits(3) == 6)
    }

    @Test func swiftLayerDoesNotRepeatWhatCurlAlreadyRetried() async {
        // curl gave up after its own 5 retries; 2 more rounds would make 18 attempts
        let ca = self.ca
        let api = Gabriel { $0.caFile = ca; $0.retry = Gabriel.Retry(baseDelay: 0.01) }
        await #expect { try await api.get(server.url("/h2/refuse/9/63")) } throws: {
            ($0 as? Gabriel.Error)?.kind == .receive
        }
        #expect(server.hits(9) == 6)
    }

    @Test func resetStreamIsAProtocolErrorAndIsNotRetried() async {
        let r = Client(caFile: ca).fetch(server.url("/h2/rst/4/2"))   // INTERNAL_ERROR
        #expect(r.error == GAB_ERR_PROTOCOL)
        #expect(r.message.contains("INTERNAL_ERROR"), "\(r.message)")
        #expect(r.events == ["complete"])
        #expect(server.hits(4) == 1)

        // the server may have acted on the request, so the Swift layer does not repeat it, even a GET
        let ca = self.ca
        let api = Gabriel { $0.caFile = ca; $0.retry = Gabriel.Retry(baseDelay: 0.01) }
        await #expect { try await api.get(server.url("/h2/rst/5/2")) } throws: {
            ($0 as? Gabriel.Error)?.kind == .protocolError
        }
        #expect(server.hits(5) == 1)
    }

    @Test func resetAfterPartOfTheBodyFailsAfterTheResponse() {
        let r = Client(caFile: ca).fetch(server.url("/h2/reset-body"))
        #expect(r.error == GAB_ERR_PROTOCOL)
        #expect(r.status == 200)
        #expect(r.events == ["response", "data", "complete"])
        #expect(r.body == pattern(20_000))
    }

    @Test func resetOfOneStreamLeavesTheOthers() {
        let client = Client(caFile: ca)
        let others = (0..<3).map { _ in client.start(server.url("/delay/300")) }
        usleep(50_000)
        let reset = client.fetch(server.url("/h2/rst/6/1"))   // PROTOCOL_ERROR
        #expect(reset.error == GAB_ERR_PROTOCOL)
        for r in others { #expect(r.wait() && r.error == GAB_OK && r.text == "ok", "\(r.message)") }
        #expect(server.connections == 1)
    }

    // MARK: GOAWAY

    @Test func gracefulGoAwayBeforeTheStreamIsRetried() {
        // GOAWAY NO_ERROR whose last stream id is below ours: the request was not processed
        let r = Client(caFile: ca).fetch(server.url("/h2/goaway/7/0"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.text == "attempt 2")
        #expect(server.connections == 2)
    }

    @Test func goAwayWithAnErrorIsNotRetried() {
        // as in Go's transport: an error code hints that the request itself was the problem
        let r = Client(caFile: ca).fetch(server.url("/h2/goaway/8/2"))
        #expect(r.error == GAB_ERR_PROTOCOL)
        #expect(server.hits(8) == 1)
    }

    @Test func goAwayAfterTheResponseMovesLaterRequestsToANewConnection() {
        let client = Client(caFile: ca)
        let last = client.fetch(server.url("/h2/goaway-after"))
        #expect(last.error == GAB_OK && last.text == "ok", "\(last.message)")
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK, "\(next.message)")
        #expect(!next.metrics.reused_connection)
        #expect(server.connections == 2)
    }

    // MARK: uploads and headers

    @Test func uploadLargerThanTheFlowControlWindow() {
        let body = pattern(3 * 1024 * 1024)   // the initial window is 64 KB
        let r = Client(caFile: ca).fetch(server.url("/echo"), method: "PUT", body: body, timeout: 30)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 20)
        #expect(r.metrics.bytes_sent == UInt64(body.count))
        #expect(r.body == body)
    }

    @Test func parallelUploadsShareOneConnection() {
        let client = Client(caFile: ca)
        let bodies = (0..<4).map { Data(repeating: UInt8($0 + 1), count: 256 * 1024) }
        let recorders = bodies.map { client.start(server.url("/echo"), method: "POST", body: $0, timeout: 30) }
        for (body, r) in zip(bodies, recorders) {
            #expect(r.wait(30) && r.error == GAB_OK, "\(r.message)")
            #expect(r.body == body)
        }
        #expect(server.connections == 1)
    }

    @Test func largeHeadersSpanSeveralFrames() {
        let client = Client(caFile: ca)
        let value = String(repeating: "v", count: 20_000)   // more than one 16 KB frame: CONTINUATION
        let sent = client.fetch(server.url("/headers"), headers: [("X-Big", value)])
        #expect(sent.error == GAB_OK, "\(sent.message)")
        #expect(sent.text.contains("x-big: \(value)"))
        let received = client.fetch(server.url("/h2/big-header/20000"))
        #expect(received.error == GAB_OK, "\(received.message)")
        #expect(received.header("X-Big") == [String(repeating: "a", count: 20_000)])
    }
}
