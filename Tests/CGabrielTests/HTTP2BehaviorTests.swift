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
}
