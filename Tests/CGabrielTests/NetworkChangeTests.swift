import CGabriel
import Foundation
import GabrielTestSupport
import Testing

/// The test server behind a proxy that can go silent, like a network that is gone.
final class SilentProxy {
    let server: TestServer
    let raw: OpaquePointer
    init(tls: Bool = false) {
        server = TestServer(tls: tls, http2: tls)
        raw = ts_proxy_start(server.port)
    }
    deinit { ts_proxy_stop(raw) }
    var connections: UInt32 { ts_proxy_connections(raw) }
    func goSilent() { ts_proxy_go_silent(raw) }
    func url(_ path: String) -> String {
        server.scheme == "https" ? "https://localhost:\(ts_proxy_port(raw))\(path)" : "http://127.0.0.1:\(ts_proxy_port(raw))\(path)"
    }
}

@Suite struct NetworkChangeTests {
    @Test func proxyForwardsAndNewConnectionsWorkAfterItGoesSilent() {
        let proxy = SilentProxy()
        let first = Client()
        #expect(first.fetch(proxy.url("/get")).text == "GET /get")
        proxy.goSilent()
        let second = Client()   // its own connections, made after the change
        #expect(second.fetch(proxy.url("/get")).text == "GET /get")
        #expect(proxy.connections == 2)
    }

    @Test func aRequestAfterAResetOpensANewConnectionAtOnce() {
        let proxy = SilentProxy()
        let client = Client()
        #expect(client.fetch(proxy.url("/get")).error == GAB_OK)
        proxy.goSilent()
        gab_client_reset_connections(client.raw)
        let start = Date()
        let r = client.fetch(proxy.url("/get"), timeout: 5)
        #expect(r.error == GAB_OK && r.text == "GET /get")
        #expect(Date().timeIntervalSince(start) < 3)   // a timeout would take 5 s or more
        #expect(proxy.connections == 2)
        #expect(!r.metrics.reused_connection)
    }

    @Test func http2RequestAfterAResetOpensANewConnectionAtOnce() {
        let proxy = SilentProxy(tls: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        #expect(client.fetch(proxy.url("/get")).httpVersion == 20)
        proxy.goSilent()
        gab_client_reset_connections(client.raw)
        let start = Date()
        let r = client.fetch(proxy.url("/get"), timeout: 5)
        #expect(r.error == GAB_OK && r.httpVersion == 20)
        #expect(Date().timeIntervalSince(start) < 3)   // a timeout would take 5 s or more
        #expect(proxy.connections == 2)
    }

    @Test func laterRequestsReuseTheNewConnection() {
        let proxy = SilentProxy()
        let client = Client()
        #expect(client.fetch(proxy.url("/get")).error == GAB_OK)
        proxy.goSilent()
        gab_client_reset_connections(client.raw)
        #expect(client.fetch(proxy.url("/get"), timeout: 5).error == GAB_OK)
        let again = client.fetch(proxy.url("/get"), timeout: 5)
        #expect(again.error == GAB_OK && again.metrics.reused_connection)
        #expect(proxy.connections == 2)
    }

    @Test func aRequestInFlightFailsAtOnce() {
        let proxy = SilentProxy()
        let client = Client()
        let r = client.start(proxy.url("/seen/1/2000"), timeout: 10)
        #expect(waitUntil { proxy.server.hits(1) == 1 })   // the request is on the wire
        let start = Date()
        proxy.goSilent()
        gab_client_reset_connections(client.raw)
        #expect(r.wait(3))
        #expect(r.error == GAB_ERR_RECEIVE)
        #expect(r.message == "the network changed")
        #expect(r.completions == 1)
        #expect(Date().timeIntervalSince(start) < 3)   // without the reset it would wait for its 10 s timeout
    }

    @Test func aWebSocketClosesWith1006() {
        let proxy = SilentProxy()
        let client = Client()
        let socket = client.openSocket(proxy.url("/ws"))
        #expect(socket.waitOpen())
        proxy.goSilent()
        gab_client_reset_connections(client.raw)
        #expect(socket.waitClose(2))
        #expect(socket.error == GAB_ERR_RECEIVE && socket.code == 1006)
        #expect(socket.reason == "the network changed" && socket.closes == 1)
    }

    @Test func aResetDropsTheTLSSessionsSoTheNextConnectionDoesAFullHandshake() {
        let server = TestServer(tls: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        #expect(client.fetch(server.url("/close")).error == GAB_OK)
        #expect(client.fetch(server.url("/close")).error == GAB_OK)
        #expect(server.resumedSessions == 1)
        gab_client_reset_connections(client.raw)
        #expect(client.fetch(server.url("/close")).error == GAB_OK)
        #expect(server.connections == 3)
        #expect(server.resumedSessions == 1)
    }

    @Test func resetOnAnIdleClientAndThenDestroyIsHarmless() {
        let server = TestServer()
        var client: Client? = Client()
        gab_client_reset_connections(client!.raw)
        gab_client_reset_connections(client!.raw)
        #expect(client!.fetch(server.url("/get")).error == GAB_OK)
        gab_client_reset_connections(client!.raw)
        client = nil
        gab_client_reset_connections(nil)
    }

    @Test func manyRequestsAcrossResetsEachCompleteOnce() {
        // HTTP/2, so that the requests of a round share one connection from the start
        let server = TestServer(tls: true, http2: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        // each round: 6 requests on the wire, a reset, then 4 more
        for round in 0..<6 {
            let held = (0..<6).map { _ in client.start(server.url("/seen/\(round)/8000"), timeout: 20) }
            #expect(waitUntil { server.hits(Int32(round)) == 6 }, "round \(round)")
            gab_client_reset_connections(client.raw)
            let after = (0..<4).map { i in client.start(server.url(i % 2 == 0 ? "/delay/20" : "/get"), timeout: 10) }
            for r in held {
                #expect(r.wait(5))   // the server answers only after 8 s: a reset that did nothing fails here
                #expect(r.completions == 1)
                #expect(r.error == GAB_ERR_RECEIVE && r.message == "the network changed", "round \(round): \(r.message)")
            }
            for r in after {
                #expect(r.wait(10))
                #expect(r.completions == 1)
                #expect(r.error == GAB_OK, "round \(round): \(r.message)")   // queued after the reset: on a new connection
            }
        }
        #expect(server.connections == 7)   // the first, then one after each reset: each reset closed the one before
    }
}

/// Polls until the condition holds, for up to `seconds`.
func waitUntil(_ seconds: Double = 10, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        usleep(2_000)
    }
    return true
}

