import CGabriel
import Foundation
import Testing

@Suite struct RedirectTests {
    let server = TestServer()
    let client = Client()

    @Test func redirectsAreFollowed() {
        let r = client.fetch(server.url("/redirect/3"))
        #expect(r.error == GAB_OK)
        #expect(r.status == 200)
        #expect(r.text == "GET /get")
        #expect(r.url == server.url("/get"))
        #expect(r.metrics.redirects == 3)
    }

    @Test func onlyTheFinalResponseIsDelivered() {
        let r = client.fetch(server.url("/redirect/2"))
        #expect(r.events == ["response", "data", "complete"])
        #expect(r.header("Location").isEmpty)
    }

    @Test func tooManyRedirectsFails() {
        let r = client.fetch(server.url("/redirect/5"), maxRedirects: 2)
        #expect(r.error == GAB_ERR_TOO_MANY_REDIRECTS)
    }

    // headers that curl keeps on a redirect (an API key, say) must not go out unencrypted
    @Test func redirectFromHTTPSToHTTPIsRefused() {
        let secure = TestServer(tls: true)
        let tls = Client(caFile: Resources.path("test-ca.pem"))
        let r = tls.fetch(secure.url("/redirect-to?\(server.url("/headers"))"), headers: [("X-Api-Key", "secret")])
        #expect(r.error == GAB_ERR_PROTOCOL, "\(r.message)")
        #expect(r.status != 200)
        #expect(!r.text.contains("secret"))
        // https to https, and http to https, are still followed
        let same = tls.fetch(secure.url("/redirect-to?\(secure.url("/get"))"))
        #expect(same.error == GAB_OK, "\(same.message)")
        #expect(same.text == "GET /get")
        let upgrade = tls.fetch(server.url("/redirect-to?\(secure.url("/get"))"))
        #expect(upgrade.error == GAB_OK, "\(upgrade.message)")
        #expect(upgrade.text == "GET /get")
        #expect(upgrade.metrics.redirects == 1)
    }

    @Test func zeroMaxRedirectsReturnsTheRedirect() {
        let r = client.fetch(server.url("/redirect/1"), maxRedirects: 0)
        #expect(r.error == GAB_OK)
        #expect(r.status == 302)
        #expect(r.header("Location") == ["/get"])
    }
}
