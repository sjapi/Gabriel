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

    @Test func requestChoosesItsTLSVersions() {
        let client = Client(caFile: Resources.path("test-ca.pem"))
        #expect(client.fetch(server.url("/tls")).text == "TLSv1.3")
        // the defaults spelled out are the defaults: the connection is reused
        let spelledOut = client.fetch(server.url("/tls"), tls: (GAB_TLS_1_2, GAB_TLS_1_3))
        #expect(spelledOut.text == "TLSv1.3" && spelledOut.metrics.reused_connection)
        #expect(client.fetch(server.url("/tls"), tls: (GAB_TLS_DEFAULT, GAB_TLS_1_2)).text == "TLSv1.2")
        #expect(client.fetch(server.url("/tls"), tls: (GAB_TLS_1_2, GAB_TLS_1_2)).text == "TLSv1.2")
        #expect(client.fetch(server.url("/tls"), tls: (GAB_TLS_1_3, GAB_TLS_DEFAULT)).text == "TLSv1.3")
        // a connection is reused only by a request with the same lowest and highest versions
        #expect(server.connections == 3)
    }

    @Test func serverBelowTheLowestVersionFails() {
        let old = TestServer(tls: true)
        old.limitToTLS12()
        let client = Client(caFile: Resources.path("test-ca.pem"))
        #expect(client.fetch(old.url("/tls")).text == "TLSv1.2")
        let r = client.fetch(old.url("/tls"), tls: (GAB_TLS_1_3, GAB_TLS_1_3))
        #expect(r.error == GAB_ERR_TLS, "\(r.message)")
        #expect(r.events == ["complete"])
    }

    @Test func invalidTLSVersionsAreRefused() {
        let client = Client(caFile: Resources.path("test-ca.pem"))
        #expect(client.start(server.url("/tls"), tls: (GAB_TLS_1_3, GAB_TLS_1_2)).task == 0)
        #expect(client.start(server.url("/tls"), tls: (gab_tls_version(rawValue: 3), GAB_TLS_DEFAULT)).task == 0)
        #expect(client.start(server.url("/tls"), tls: (GAB_TLS_DEFAULT, gab_tls_version(rawValue: 9))).task == 0)
    }
}
