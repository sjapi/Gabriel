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
        let slow = client.start(server.url("/delay/1500"))
        usleep(100_000)
        let fast = (0..<5).map { _ in client.start(server.url("/get")) }
        for r in fast {
            #expect(r.wait(1), "a fast stream waited for the slow one")
            #expect(r.error == GAB_OK && r.text == "GET /get")
        }
        #expect(slow.completions == 0)
        #expect(slow.wait() && slow.error == GAB_OK)
        #expect(server.connections == 1)
    }

    // MARK: cancellation

    @Test func cancellingOneStreamLeavesTheOthersRunning() {
        let client = Client(caFile: ca)
        let others = (0..<5).map { _ in client.start(server.url("/delay/400")) }
        let victim = client.start(server.url("/delay/5000"))
        usleep(100_000)
        let started = Date()
        #expect(gab_client_cancel(client.raw, victim.task))
        #expect(victim.wait(1) && victim.error == GAB_ERR_CANCELLED)
        #expect(Date().timeIntervalSince(started) < 1)
        for r in others { #expect(r.wait() && r.error == GAB_OK && r.text == "ok", "\(r.message)") }
        #expect(server.connections == 1)
    }

    @Test func connectionIsReusedAfterACancel() {
        let client = Client(caFile: ca)
        let victim = client.start(server.url("/delay/5000"))
        usleep(100_000)
        gab_client_cancel(client.raw, victim.task)
        #expect(victim.wait(2) && victim.error == GAB_ERR_CANCELLED)
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK && next.text == "GET /get")
        #expect(next.metrics.reused_connection)
        #expect(server.connections == 1)
    }

    @Test func cancelledDownloadDoesNotStallTheConnection() {
        let client = Client(caFile: ca)
        let big = client.start(server.url("/bytes/20000000"), timeout: 30)
        let deadline = Date().addingTimeInterval(5)
        while big.chunks == 0 && Date() < deadline { usleep(1000) }
        gab_client_cancel(client.raw, big.task)
        #expect(big.wait() && big.error == GAB_ERR_CANCELLED)
        // the unread data of the cancelled stream must not use up the connection's window
        let next = client.fetch(server.url("/bytes/300000"))
        #expect(next.error == GAB_OK && next.body == pattern(300_000), "\(next.message)")
        #expect(next.metrics.reused_connection)
    }

    @Test func cancellingOneTaskLeavesItsSiblings() async throws {
        let ca = self.ca
        let api = Gabriel { $0.caFile = ca }
        let slow = Gabriel.Request(url: URL(string: server.url("/delay/5000"))!)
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
}
