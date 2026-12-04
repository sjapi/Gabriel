import CGabriel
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

    @Test func zeroMaxRedirectsReturnsTheRedirect() {
        let r = client.fetch(server.url("/redirect/1"), maxRedirects: 0)
        #expect(r.error == GAB_OK)
        #expect(r.status == 302)
        #expect(r.header("Location") == ["/get"])
    }
}
