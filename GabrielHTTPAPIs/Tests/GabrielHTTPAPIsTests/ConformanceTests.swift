import GabrielHTTPAPIs
import HTTPClientConformance
import Testing

@Suite struct ConformanceTests {
    @available(anyAppleOS 27.0, *)
    @Test func conformance() async throws {
        let client = GabrielHTTPClient()
        try await runConformanceTests(excluding: [
            // no cookie store: Gabriel sends the Cookie headers a request has (see NOTES.md)
            .testBasicCookieSetAndUse,
            // no HTTP cache: If-None-Match is the caller's (see NOTES.md)
            .testETag,
            // curl reads "Http/1.1" as HTTP/1.1, as it does every case of the name (see NOTES.md)
            .testBadHTTPCase,
        ]) {
            client
        }
    }
}
