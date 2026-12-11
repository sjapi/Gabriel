import CGabriel
import Foundation
import Testing

@Suite struct RequestTests {
    let server = TestServer()
    let client = Client()

    @Test func getReturnsBodyAndStatus() {
        let r = client.fetch(server.url("/get"))
        #expect(r.error == GAB_OK)
        #expect(r.status == 200)
        #expect(r.text == "GET /get")
        #expect(r.httpVersion == 11)
    }

    @Test(arguments: ["POST", "PUT", "PATCH", "DELETE", "OPTIONS"])
    func methodsAreSent(method: String) {
        let r = client.fetch(server.url("/method"), method: method)
        #expect(r.text == method)
    }

    @Test func headIsSentWithoutBody() {
        let r = client.fetch(server.url("/get"), method: "HEAD")
        #expect(r.error == GAB_OK && r.status == 200 && r.body.isEmpty)
        #expect(r.header("Content-Length") == ["9"])   // length of "HEAD /get", body not sent
    }

    @Test func customHeadersAreSent() {
        let r = client.fetch(server.url("/headers"), headers: [("X-Token", "abc 123"), ("Accept", "text/plain")])
        #expect(r.text.contains("X-Token: abc 123"))
        #expect(r.text.contains("Accept: text/plain"))
    }

    @Test func emptyHeaderValuesAreSent() {
        // curl reads "Accept:" as "remove the header"; an empty value must still be sent
        let r = client.fetch(server.url("/headers"), headers: [("X-Empty", ""), ("Accept", "")])
        #expect(r.text.contains("X-Empty: \r\n") || r.text.contains("X-Empty:\r\n"), "\(r.text)")
        #expect(r.text.contains("Accept:"), "\(r.text)")
        #expect(!r.text.contains("*/*"))
    }

    @Test func blankHeaderValuesAreSentEmpty() {
        // "Accept:  " would also make curl remove the header and leave out its own Accept
        let r = client.fetch(server.url("/headers"), headers: [("X-Blank", "  "), ("Accept", " \t")])
        #expect(r.text.contains("X-Blank: \r\n") || r.text.contains("X-Blank:\r\n"), "\(r.text)")
        #expect(r.text.contains("Accept:"), "\(r.text)")
        #expect(!r.text.contains("*/*"))
    }

    @Test func tabsInHeaderValuesAndUserAgentsAreSent() {
        let tabbed = Client(userAgent: "Demo\t1.0")
        let r = tabbed.fetch(server.url("/headers"), headers: [("X-Tab", "a\tb")])
        #expect(r.text.contains("X-Tab: a\tb"), "\(r.text)")
        #expect(r.text.contains("User-Agent: Demo\t1.0"), "\(r.text)")
    }

    // curl is built without its own authentication (scripts/build-deps.sh)
    @Test func credentialsInTheURLAreNotSent() {
        let r = client.fetch(server.url("/headers").replacingOccurrences(of: "://", with: "://user:secret@"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(!r.text.contains("Authorization"))
    }

    @Test func defaultUserAgentIdentifiesGabriel() {
        let r = client.fetch(server.url("/headers"))
        #expect(r.text.contains("User-Agent: Gabriel/"))
    }

    @Test func customUserAgent() {
        let custom = Client(userAgent: "Demo/1.0")
        let r = custom.fetch(server.url("/headers"))
        #expect(r.text.contains("User-Agent: Demo/1.0"))
    }

    @Test func postBodyIsEchoed() {
        let body = Data("{\"hello\":\"world\"}".utf8)
        let r = client.fetch(server.url("/echo"), method: "POST", headers: [("Content-Type", "application/json")], body: body)
        #expect(r.body == body)
        #expect(r.header("Content-Type") == ["application/json"])
        #expect(r.metrics.bytes_sent == UInt64(body.count))
    }

    @Test func largeUploadIsEchoed() {
        let body = pattern(3 * 1024 * 1024)
        let r = client.fetch(server.url("/echo"), method: "PUT", body: body, timeout: 30)
        #expect(r.error == GAB_OK)
        #expect(r.body == body)
    }

    @Test func emptyPostBodyIsAllowed() {
        let r = client.fetch(server.url("/echo"), method: "POST", body: Data())
        #expect(r.error == GAB_OK && r.body.isEmpty)
    }
}
