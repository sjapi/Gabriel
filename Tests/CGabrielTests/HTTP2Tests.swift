import CGabriel
import Foundation
import GabrielNet
import Testing

@Suite(.serialized) struct HTTP2Tests {
    let server = TestServer(tls: true, http2: true)
    let ca = Resources.path("test-ca.pem")

    @Test func automaticNegotiatesHTTP2() {
        let r = Client(caFile: ca).fetch(server.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 20)
        #expect(r.status == 200)
        #expect(r.text == "GET /get")
    }

    @Test func http1IsForcedOnAnHTTP2Server() {
        let r = Client(caFile: ca, httpVersion: GAB_HTTP_1_1).fetch(server.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 11)
        #expect(r.text == "GET /get")
    }

    @Test func automaticFallsBackToHTTP1() {
        let http1Only = TestServer(tls: true)
        let r = Client(caFile: ca).fetch(http1Only.url("/get"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.httpVersion == 11)
    }

    @Test func plainHTTPStaysHTTP1() {
        let plain = TestServer()
        let r = Client().fetch(plain.url("/get"))
        #expect(r.httpVersion == 11)
    }

    @Test func parallelRequestsShareOneConnection() {
        let client = Client(caFile: ca)
        let recorders = (0..<10).map { i in client.start(server.url("/bytes/\(1000 + i)")) }
        for (i, r) in recorders.enumerated() {
            #expect(r.wait() && r.error == GAB_OK, "\(r.message)")
            #expect(r.httpVersion == 20)
            #expect(r.body == pattern(1000 + i))
        }
        #expect(server.connections == 1)
        #expect(recorders.filter { $0.metrics.reused_connection }.count == 9)
    }

    @Test func http1OpensConnectionsInParallel() {
        let client = Client(caFile: ca, httpVersion: GAB_HTTP_1_1)
        let recorders = (0..<4).map { _ in client.start(server.url("/delay/100")) }
        for r in recorders { #expect(r.wait() && r.error == GAB_OK) }
        #expect(server.connections > 1)
    }

    @Test func bodiesAndHeaders() {
        let client = Client(caFile: ca)
        let echo = client.fetch(server.url("/echo"), method: "POST", headers: [("Content-Type", "text/x-test")],
                                body: Data("ping".utf8))
        #expect(echo.httpVersion == 20)
        #expect(echo.text == "ping")
        #expect(echo.header("Content-Type") == ["text/x-test"])

        let sent = client.fetch(server.url("/headers"), headers: [("X-Token", "abc")])
        #expect(sent.text.lowercased().contains("x-token: abc"))

        let out = client.fetch(server.url("/headers-out"))
        #expect(out.header("X-Custom") == ["hello"])
        #expect(out.header("x-multi") == ["a", "b"])
        #expect(out.headers.allSatisfy { $0.0 == $0.0.lowercased() }, "HTTP/2 header names are lowercase")

        let big = client.fetch(server.url("/bytes/300000"))   // larger than the 64 KB initial flow-control window
        #expect(big.body == pattern(300_000))
        #expect(client.fetch(server.url("/gzip")).text == String(repeating: "hello gzip ", count: 100))
        let head = client.fetch(server.url("/get"), method: "HEAD")
        #expect(head.status == 200 && head.body.isEmpty)
    }

    @Test func redirectsAndErrors() {
        let client = Client(caFile: ca)
        let redirected = client.fetch(server.url("/redirect/3"))
        #expect(redirected.httpVersion == 20)
        #expect(redirected.text == "GET /get")
        #expect(redirected.metrics.redirects == 3)

        let missing = client.fetch(server.url("/status/404"))
        #expect(missing.error == GAB_OK && missing.status == 404)
        #expect(client.fetch(server.url("/status/204")).status == 204)

        let slow = client.fetch(server.url("/delay/2000"), timeout: 0.2)
        #expect(slow.error == GAB_ERR_TIMEOUT)
    }

    @Test(.enabled(if: liveTestsEnabled, "set GABRIEL_OFFLINE=1 to skip"))
    func realSiteNegotiatesHTTP2() {
        let r = Client().fetch("https://example.com/", timeout: 20)
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.status == 200)
        #expect(r.httpVersion == 20)
    }

    @Test func swiftConfigurationChoosesTheVersion() async throws {
        let ca = self.ca
        let automatic = Gabriel { $0.caFile = ca }
        #expect(try await automatic.data(for: Gabriel.Request(url: URL(string: server.url("/get"))!)).httpVersion == 20)
        let http1 = Gabriel { $0.caFile = ca; $0.httpVersion = .http1 }
        #expect(try await http1.data(for: Gabriel.Request(url: URL(string: server.url("/get"))!)).httpVersion == 11)
    }
}
