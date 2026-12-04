import CGabriel
import Foundation
import Testing

@Suite struct StreamingTests {
    let server = TestServer()
    let client = Client()

    @Test func chunkedBodyArrivesInPieces() {
        let r = client.fetch(server.url("/stream/5"))
        #expect(r.error == GAB_OK)
        #expect(r.text == (0..<5).map { "chunk-\($0)\n" }.joined())
        #expect(r.chunks >= 5)
    }

    @Test func callbacksFollowTheContract() {
        let r = client.fetch(server.url("/stream/3"))
        #expect(r.events == ["response", "data", "complete"])
        #expect(r.completions == 1)
    }

    @Test func firstChunkArrivesBeforeTheStreamEnds() {
        let r = client.start(server.url("/stream/20"))
        let deadline = Date().addingTimeInterval(2)
        while r.chunks == 0 && Date() < deadline { usleep(1000) }
        #expect(r.chunks > 0)
        #expect(r.completions == 0)   // 20 chunks x 30 ms are still on their way
        #expect(r.wait())
    }
}
