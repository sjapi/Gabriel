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
        let start = Date()
        let r = client.start(proxy.url("/delay/2000"), timeout: 10)
        usleep(200_000)
        proxy.goSilent()
        gab_client_reset_connections(client.raw)
        #expect(r.wait(3))
        #expect(r.error == GAB_ERR_RECEIVE)
        #expect(r.message == "the network changed")
        #expect(r.completions == 1)
        #expect(Date().timeIntervalSince(start) < 3)   // a timeout would take 5 s or more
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
        let server = TestServer()
        let client = Client()
        var recorders: [Recorder] = []
        for i in 0..<60 {
            recorders.append(client.start(server.url(i % 3 == 0 ? "/delay/50" : "/get"), timeout: 5))
            if i % 10 == 0 { gab_client_reset_connections(client.raw) }
        }
        for r in recorders {
            #expect(r.wait(10))
            #expect(r.completions == 1)
            #expect(r.error == GAB_OK || r.error == GAB_ERR_RECEIVE)
        }
    }
}
