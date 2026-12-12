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
}
