import CGabriel
import Foundation
import GabrielNet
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

    @Test func oneMatchingPinOfSeveralIsAccepted() {
        let client = Client(caFile: Resources.path("test-ca.pem"), pin: "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=;\(Resources.pin)")
        #expect(client.fetch(server.url("/get")).error == GAB_OK)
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

    // MARK: Swift API

    @Test func swiftAPIRejectsAnUntrustedCertificate() async {
        let api = Gabriel()
        await #expect { try await api.get(server.url("/get")) } throws: {
            ($0 as? Gabriel.Error)?.kind == .tls
        }
    }

    @Test func swiftAPITrustsTheCAFileAndChecksThePin() async throws {
        let ca = Resources.path("test-ca.pem"), pin = Resources.pin
        let pinned = Gabriel { $0.caFile = ca; $0.pinnedPublicKey = pin }
        #expect(try await pinned.get(server.url("/get")).text == "GET /get")

        let wrong = Gabriel { $0.caFile = ca; $0.pinnedPublicKey = "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" }
        await #expect { try await wrong.get(server.url("/get")) } throws: {
            ($0 as? Gabriel.Error)?.kind == .tls
        }
    }

    // MARK: System trust (needs the internet)

    // OpenSSL has no CA certificates of its own here: a real site verifies only
    // through Apple SecTrust.
    @Test(.enabled(if: liveTestsEnabled, "set GABRIEL_OFFLINE=1 to skip"))
    func systemTrustStoreVerifiesARealSite() {
        let client = Client()
        let r = client.fetch("https://example.com/", timeout: 20)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.status == 200)
    }

    @Test(.enabled(if: liveTestsEnabled, "set GABRIEL_OFFLINE=1 to skip"))
    func caFileReplacesTheSystemTrustStore() {
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let r = client.fetch("https://example.com/", timeout: 20)
        #expect(r.error == GAB_ERR_TLS, "\(r.message)")
    }
}
