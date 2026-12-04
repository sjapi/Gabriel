import CGabriel
import Foundation
import Testing

@Suite struct TLSTests {
    let server = TestServer(tls: true)

    @Test func untrustedCertificateIsRejectedByDefault() {
        let client = Client()
        let r = client.fetch(server.url("/get"))
        #expect(r.error == GAB_ERR_TLS)
        #expect(r.events == ["complete"])
    }

    @Test func customCAIsTrusted() {
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let r = client.fetch(server.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.text == "GET /get")
        #expect(r.metrics.tls_handshake > 0)
    }

    @Test func matchingPinIsAccepted() {
        let client = Client(caFile: Resources.path("test-ca.pem"), pin: Resources.pin)
        #expect(client.fetch(server.url("/get")).error == GAB_OK)
    }

    @Test func wrongPinIsRejected() {
        let client = Client(caFile: Resources.path("test-ca.pem"), pin: "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        #expect(client.fetch(server.url("/get")).error == GAB_ERR_TLS)
    }

    @Test func hostnameMismatchIsRejected() {
        let client = Client(caFile: Resources.path("test-ca.pem"))
        // the certificate names only "localhost"
        let url = server.url("/get").replacingOccurrences(of: "localhost", with: "127.0.0.1")
        #expect(client.fetch(url).error == GAB_ERR_TLS)
    }

    @Test func newConnectionsResumeTheTLSSession() {
        let client = Client(caFile: Resources.path("test-ca.pem"))
        for _ in 0..<3 { #expect(client.fetch(server.url("/close")).error == GAB_OK) }
        #expect(server.connections == 3)
        #expect(server.resumedSessions == 2)
    }

    @Test(.enabled(if: liveTestsEnabled, "set GABRIEL_OFFLINE=1 to skip"))
    func systemTrustStoreVerifiesARealSite() {
        let client = Client()
        let r = client.fetch("https://example.com/", timeout: 20)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.status == 200)
    }
}
