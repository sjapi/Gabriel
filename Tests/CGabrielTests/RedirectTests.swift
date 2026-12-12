import CGabriel
import Foundation
import GabrielTestSupport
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

    // the caller's headers the test server saw, from /request
    private func sent(_ r: Recorder) -> [String] {
        r.text.components(separatedBy: "\r\n")
    }

    private let secrets: [(String, String)] = [
        ("X-Api-Key", "secret-key"), ("Authorization", "Bearer secret-token"), ("Cookie", "session=secret"),
        ("Accept", "application/json"), ("Accept-Language", "fr"), ("X-Trace", "trace-1"),
    ]

    @Test func sameOriginRedirectKeepsEveryHeader() {
        let r = client.fetch(server.url("/redirect-to?\(server.url("/request"))"), headers: secrets)
        #expect(r.error == GAB_OK, "\(r.message)")
        let lines = sent(r)
        for (name, value) in secrets { #expect(lines.contains("\(name): \(value)")) }
        #expect(r.metrics.redirects == 1)
        #expect(r.url == server.url("/request"))
    }

    @Test func hostIsComparedIgnoringCase() {
        let target = "http://LocalHost:\(server.port)/request"
        let r = client.fetch("http://localhost:\(server.port)/redirect-to?\(target)", headers: secrets)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(sent(r).contains("X-Api-Key: secret-key"))
    }

    @Test(arguments: [false, true])
    func crossOriginRedirectKeepsOnlySafeHeaders(otherPort: Bool) {
        // another port, or the same server under another host name
        let other = TestServer()
        let target = otherPort ? other.url("/request") : "http://localhost:\(server.port)/request"
        let agent = Client(userAgent: "Agent/1")
        let r = agent.fetch(server.url("/redirect-code/302?\(target)"), headers: secrets + [("User-Agent", "Custom/2")])
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.status == 200)
        #expect(r.url == target)
        #expect(r.metrics.redirects == 1)
        #expect(r.events == ["response", "data", "complete"])
        #expect(!r.text.contains("moved"))
        let lines = sent(r)
        #expect(lines.first == "GET")
        #expect(lines.contains("Accept: application/json"))
        #expect(lines.contains("Accept-Language: fr"))
        #expect(lines.contains("User-Agent: Agent/1"))
        #expect(!r.text.contains("secret"))
        #expect(!r.text.contains("trace-1"))
        #expect(!r.text.contains("Custom/2"))
    }

    @Test func headersStayReducedAfterComingBackToTheFirstOrigin() {
        let other = TestServer()
        let back = other.url("/redirect-to?\(server.url("/request"))")
        let r = client.fetch(server.url("/redirect-to?\(back)"), headers: secrets)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.url == server.url("/request"))
        #expect(r.metrics.redirects == 2)
        #expect(sent(r).contains("Accept: application/json"))
        #expect(!r.text.contains("secret"))
        #expect(!r.text.contains("trace-1"))
    }

    @Test func maxRedirectsCountsCrossOriginRedirects() {
        let other = TestServer()
        let chain = server.url("/redirect-to?\(other.url("/redirect-to?\(server.url("/get"))"))")
        #expect(client.fetch(chain, maxRedirects: 1).error == GAB_ERR_TOO_MANY_REDIRECTS)
        let r = client.fetch(chain, maxRedirects: 2)
        #expect(r.error == GAB_OK)
        #expect(r.text == "GET /get")
    }

    @Test func httpsCrossOriginRedirectDropsHeaders() {
        let a = TestServer(tls: true), b = TestServer(tls: true)
        let tls = Client(caFile: Resources.path("test-ca.pem"))
        let r = tls.fetch(a.url("/redirect-to?\(b.url("/request"))"), headers: secrets)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.url == b.url("/request"))
        #expect(sent(r).contains("Accept-Language: fr"))
        #expect(!r.text.contains("secret"))
    }

    @Test func postAfter303ToAnotherOriginIsAGetWithoutBody() {
        let other = TestServer()
        let r = client.fetch(server.url("/redirect-code/303?\(other.url("/request"))"), method: "POST",
                             headers: secrets + [("Content-Type", "text/plain")], body: Data("payload".utf8))
        #expect(r.error == GAB_OK, "\(r.message)")
        let lines = sent(r)
        #expect(lines.first == "GET")
        #expect(!lines.contains { $0.hasPrefix("Content-Type") || $0.hasPrefix("Content-Length") })
        #expect(!r.text.contains("payload"))
        #expect(!r.text.contains("secret"))
        #expect(r.metrics.bytes_sent == 0)
    }

    // browser rules (Fetch): 301 and 302 turn POST into GET, 303 every method but GET and HEAD;
    // other redirects send the same method and body again
    @Test(arguments: [(301, "POST", "GET"), (302, "POST", "GET"), (303, "PUT", "GET"), (307, "POST", "POST"),
                      (308, "PUT", "PUT"), (301, "PUT", "PUT"), (302, "DELETE", "DELETE")])
    func methodAndBodyAfterARedirect(code: Int, method: String, expected: String) {
        let r = client.fetch(server.url("/redirect-code/\(code)?/request"), method: method,
                             headers: [("Content-Type", "text/plain"), ("X-Api-Key", "k")], body: Data("payload".utf8))
        #expect(r.error == GAB_OK, "\(r.message)")
        let lines = sent(r)
        #expect(lines.first == expected)
        #expect(lines.contains("X-Api-Key: k")) // same origin
        let keepsBody = expected != "GET"
        #expect(lines.contains("Content-Type: text/plain") == keepsBody)
        #expect(r.text.hasSuffix("\r\n\r\npayload") == keepsBody)
    }

    @Test func crossOriginRedirectKeepsTheBodyAndItsTypeFor307() {
        let other = TestServer()
        let r = client.fetch(server.url("/redirect-code/307?\(other.url("/request"))"), method: "POST",
                             headers: secrets + [("Content-Type", "text/plain")], body: Data("payload".utf8))
        #expect(r.error == GAB_OK, "\(r.message)")
        let lines = sent(r)
        #expect(lines.first == "POST")
        #expect(lines.contains("Content-Type: text/plain"))
        #expect(r.text.hasSuffix("\r\n\r\npayload"))
        #expect(!r.text.contains("secret"))
    }

    @Test func timeoutCoversTheWholeChain() {
        // three hops of 400 ms each: every one fits in the timeout, all of them do not
        let other = TestServer()
        let chain = server.url("/delay/400?\(other.url("/delay/400?\(server.url("/delay/400"))"))")
        let started = Date()
        let r = client.fetch(chain, timeout: 1)
        #expect(r.error == GAB_ERR_TIMEOUT, "\(r.message)")
        #expect(Date().timeIntervalSince(started) < 1.5)
        // new servers: the ones above may still sleep on the request that timed out
        let first = TestServer(), second = TestServer()
        let fresh = first.url("/delay/400?\(second.url("/delay/400?\(first.url("/delay/400"))"))")
        let ok = client.fetch(fresh, timeout: 10)
        #expect(ok.error == GAB_OK, "\(ok.message)")
        #expect(ok.text == "ok")
    }

    @Test func http2RedirectsReuseTheConnection() {
        let h2 = TestServer(tls: true, http2: true)
        let r = Client(caFile: Resources.path("test-ca.pem")).fetch(h2.url("/redirect-to?/redirect-to?/redirect-to?/request"),
                                                                    headers: [("X-Api-Key", "k")])
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 20)
        #expect(r.url == h2.url("/request"))
        #expect(r.text.lowercased().contains("x-api-key: k")) // HTTP/2 header names are lowercase
        #expect(r.metrics.redirects == 3)
        #expect(h2.connections == 1)
    }

    @Test(.enabled(if: ts_server_http3_supported(), "built without ngtcp2 and nghttp3"))
    func http3RedirectsAreFollowed() {
        let h3 = TestServer(http3: false)
        let r = Client(caFile: Resources.path("test-ca.pem"), httpVersion: GAB_HTTP_3).fetch(h3.url("/redirect-to?/request"),
                                                                                          headers: [("X-Api-Key", "k")])
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 30)
        #expect(r.metrics.redirects == 1)
        #expect(r.text.lowercased().contains("x-api-key: k")) // HTTP/3 header names are lowercase
    }

    @Test func crossOriginRedirectKeepsRangeConditionalAndCacheHeaders() {
        let other = TestServer()
        let kept = [("Range", "bytes=0-9"), ("If-Range", "\"v1\""), ("If-None-Match", "\"v1\""),
                    ("If-Modified-Since", "Sat, 12 Dec 2026 10:00:00 GMT"), ("If-Match", "\"v2\""),
                    ("If-Unmodified-Since", "Sat, 12 Dec 2026 11:00:00 GMT"), ("Last-Event-ID", "42"),
                    ("Cache-Control", "no-cache"), ("Content-Language", "de")]
        let r = client.fetch(server.url("/redirect-to?\(other.url("/request"))"), headers: kept + secrets)
        #expect(r.error == GAB_OK, "\(r.message)")
        let lines = sent(r)
        for (name, value) in kept { #expect(lines.contains("\(name): \(value)")) }
        #expect(!r.text.contains("secret"))
    }

    @Test func crossOriginBodyKeepsContentTypeAndEncoding() {
        let other = TestServer()
        let r = client.fetch(server.url("/redirect-code/308?\(other.url("/request"))"), method: "PUT",
                             headers: secrets + [("Content-Type", "text/plain"), ("Content-Encoding", "br")],
                             body: Data("payload".utf8))
        #expect(r.error == GAB_OK, "\(r.message)")
        let lines = sent(r)
        #expect(lines.first == "PUT")
        #expect(lines.contains("Content-Type: text/plain"))
        #expect(lines.contains("Content-Encoding: br"))
        #expect(!r.text.contains("secret"))
    }

    @Test func crossOrigin307PostWithoutAContentTypeGetsNone() {
        // the empty Content-Type line must survive, or curl labels the body form-urlencoded
        let other = TestServer()
        let r = client.fetch(server.url("/redirect-code/307?\(other.url("/request"))"), method: "POST",
                             headers: secrets, body: Data("payload".utf8))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(sent(r).first == "POST")
        #expect(!r.text.contains("Content-Type"))
        #expect(r.text.hasSuffix("\r\n\r\npayload"))
    }

    @Test(arguments: [301, 303])
    func headStaysHead(code: Int) {
        let r = client.fetch(server.url("/redirect-code/\(code)?/get"), method: "HEAD")
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.status == 200)
        #expect(r.header("Content-Length") == ["9"]) // "HEAD /get"; a GET would have 8
        #expect(r.body.isEmpty)
    }

    @Test(arguments: [300, 304])
    func onlyFetchRedirectCodesAreFollowed(code: Int) {
        let r = client.fetch(server.url("/redirect-code/\(code)?/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.status == code)
        #expect(r.header("Location") == ["/get"])
        #expect(r.metrics.redirects == 0)
        #expect(r.text == (code == 300 ? "moved" : ""))
    }

    @Test func longRedirectBodyIsCutOff() {
        let started = Date()
        let r = client.fetch(server.url("/redirect-endless?/get"), timeout: 10)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.text == "GET /get")
        #expect(r.metrics.redirects == 1)
        #expect(Date().timeIntervalSince(started) < 3)
    }

    @Test func redirectBodyThatDoesNotDecodeIsIgnored() {
        let r = client.fetch(server.url("/redirect-gzip?/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.text == "GET /get")
    }

    @Test func httpsToHTTPIsRefusedOnALaterHop() {
        let a = TestServer(tls: true), b = TestServer(tls: true)
        let tls = Client(caFile: Resources.path("test-ca.pem"))
        let r = tls.fetch(a.url("/redirect-to?\(b.url("/redirect-to?\(server.url("/request"))"))"), headers: secrets)
        #expect(r.error == GAB_ERR_PROTOCOL, "\(r.message)")
        #expect(!r.text.contains("secret"))
    }

    @Test(arguments: ["ftp://127.0.0.1/file", "mailto:someone@example.com", "file:///etc/passwd"])
    func redirectToAnotherSchemeFails(location: String) {
        let r = client.fetch(server.url("/redirect-to?\(location)"))
        #expect(r.error == GAB_ERR_PROTOCOL, "\(r.message)")
    }

    @Test func cancelInTheMiddleOfAChain() {
        let other = TestServer()
        let r = client.start(server.url("/redirect-to?\(other.url("/hang"))"), timeout: 30)
        Thread.sleep(forTimeInterval: 0.3) // the redirect is followed; /hang never answers
        let started = Date()
        #expect(gab_client_cancel(client.raw, r.task))
        #expect(r.wait())
        #expect(r.error == GAB_ERR_CANCELLED)
        #expect(r.completions == 1)
        #expect(r.events == ["complete"])
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test(arguments: [false, true])
    func redirectDropsAUserAndPassword(inLocation: Bool) {
        // in the first URL (a relative Location keeps it), or in the Location itself
        let base = "http://\(inLocation ? "" : "user:pw@")127.0.0.1:\(server.port)"
        let location = inLocation ? "http://user:pw@127.0.0.1:\(server.port)/request" : "/request"
        let r = client.fetch("\(base)/redirect-to?\(location)")
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.url == server.url("/request"))
        #expect(!r.text.contains("Authorization"))
    }

    // curl 8.24 passes no blank line after trailers; this guards against one that would
    @Test func locationInATrailerIsNotARedirect() {
        let r = client.fetch(server.url("/trailer-location"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.status == 301)
        #expect(r.text == "moved")
        #expect(r.metrics.redirects == 0)
        #expect(r.events == ["response", "data", "complete"])
    }

    @Test func zeroMaxRedirectsReturnsTheRedirect() {
        let r = client.fetch(server.url("/redirect/1"), maxRedirects: 0)
        #expect(r.error == GAB_OK)
        #expect(r.status == 302)
        #expect(r.header("Location") == ["/get"])
    }
}
