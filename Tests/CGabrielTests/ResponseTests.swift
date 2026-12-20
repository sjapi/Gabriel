import CGabriel
import Foundation
import Testing

@Suite struct ResponseTests {
    let server = TestServer()
    let client = Client()

    @Test(arguments: [201, 400, 404, 500])
    func statusCodesAreResponsesNotErrors(code: Int) {
        let r = client.fetch(server.url("/status/\(code)"))
        #expect(r.error == GAB_OK)
        #expect(r.status == code)
        #expect(r.text == "status \(code)")
    }

    @Test func noContentHasEmptyBody() {
        let r = client.fetch(server.url("/status/204"))
        #expect(r.error == GAB_OK && r.status == 204 && r.body.isEmpty)
        #expect(r.events == ["response", "complete"])
    }

    @Test func headersArriveInOrderWithDuplicates() {
        let r = client.fetch(server.url("/headers-out"))
        #expect(r.header("X-Custom") == ["hello"])
        #expect(r.header("x-multi") == ["a", "b"])
        #expect(!r.headers.contains { $0.0.hasPrefix("HTTP/") })
    }

    @Test func largeBodyArrivesIntact() {
        let r = client.fetch(server.url("/bytes/5000000"), timeout: 30)
        #expect(r.body == pattern(5_000_000))
        #expect(r.metrics.bytes_received == 5_000_000)
        #expect(r.chunks > 1)
    }

    @Test func gzipIsDecoded() {
        let r = client.fetch(server.url("/gzip"))
        #expect(r.text == String(repeating: "hello gzip ", count: 100))
        #expect(r.header("Content-Encoding") == ["gzip"])
    }

    @Test func effectiveURLAndMetricsAreReported() {
        let r = client.fetch(server.url("/get"))
        #expect(r.url == server.url("/get"))
        #expect(r.metrics.total > 0)
        #expect(r.metrics.connect <= r.metrics.first_byte)
        #expect(r.metrics.first_byte <= r.metrics.total)
        #expect(r.metrics.redirects == 0)
    }

    @Test func serverClosingConnectionStillCompletes() {
        let r = client.fetch(server.url("/close"))
        #expect(r.error == GAB_OK && r.text == "ok")
        let again = client.fetch(server.url("/get"))
        #expect(again.error == GAB_OK)
    }

    @Test func trailersArriveAfterTheBody() {
        let r = client.fetch(server.url("/trailers"), recorder: Recorder(trailers: true))
        #expect(r.error == GAB_OK && r.text == "hello")
        #expect(r.events == ["response", "data", "trailers", "complete"])
        #expect(r.trailers.map { "\($0.0): \($0.1)" } == ["X-One: 1", "X-Two: 2"])
        #expect(r.header("X-One").isEmpty)
    }

    @Test func trailersOfAnEmptyBodyAreNotHeaders() {
        let r = client.fetch(server.url("/trailers-only"), recorder: Recorder(trailers: true))
        #expect(r.error == GAB_OK && r.body.isEmpty)
        #expect(r.events == ["response", "trailers", "complete"])
        #expect(r.trailers.map { "\($0.0): \($0.1)" } == ["X-One: 1"])
        #expect(r.header("X-One").isEmpty)
    }

    @Test func noTrailersNoCall() {
        let r = client.fetch(server.url("/get"), recorder: Recorder(trailers: true))
        #expect(r.events == ["response", "data", "complete"])
        let dropped = client.fetch(server.url("/trailers"))
        #expect(dropped.events == ["response", "data", "complete"] && dropped.header("X-One").isEmpty)
    }

    @Test func trailersOfAnEmptyBodyAreDroppedWithoutOnTrailers() {
        let r = client.fetch(server.url("/trailers-only"))
        #expect(r.error == GAB_OK && r.events == ["response", "complete"])
        #expect(r.header("X-One").isEmpty)
    }

    @Test func trailersOfAReturnedRedirect() {
        let r = client.fetch(server.url("/trailer-location"), maxRedirects: 0, recorder: Recorder(trailers: true))
        #expect(r.status == 301 && r.text == "moved")
        #expect(r.trailers.map { "\($0.0): \($0.1)" } == ["Location: /get"])
    }

    @Test func trailersArriveOverHTTP2() {
        let tls = TestServer(tls: true, http2: true)
        let r = Client(caFile: Resources.path("test-ca.pem")).fetch(tls.url("/h2/trailers"), recorder: Recorder(trailers: true))
        #expect(r.error == GAB_OK && r.httpVersion == 20 && r.text == "hello")
        #expect(r.trailers.map { "\($0.0): \($0.1)" } == ["x-one: 1", "x-two: 2"])
        #expect(r.header("x-one").isEmpty)
    }
}
