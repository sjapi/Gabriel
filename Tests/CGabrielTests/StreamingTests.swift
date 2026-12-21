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

    @Test func pausedResponseDeliversNothingUntilResumed() {
        let r = Recorder()
        nonisolated(unsafe) let raw = client.raw
        r.onResponse = {
            // on_response has no task, and could in theory come before start sets it
            while r.task == 0 { usleep(100) }
            #expect(gab_client_pause_response(raw, r.task, true))
        }
        client.start(server.url("/bytes/1000000"), recorder: r)
        usleep(300_000)
        #expect(r.events == ["response"])
        #expect(r.body.isEmpty && r.completions == 0)
        #expect(gab_client_pause_response(client.raw, r.task, false))
        #expect(r.wait() && r.error == GAB_OK)
        #expect(r.body == pattern(1_000_000))
    }

    @Test func bodyArrivesWholeThroughManyPauses() {
        let r = client.start(server.url("/bytes/2000000"))
        while !r.wait(0.002) {
            gab_client_pause_response(client.raw, r.task, true)
            usleep(2000)
            gab_client_pause_response(client.raw, r.task, false)
        }
        #expect(r.error == GAB_OK)
        #expect(r.body == pattern(2_000_000))
    }

    @Test func pausedHTTP2StreamDoesNotHoldUpTheConnection() {
        let tls = TestServer(tls: true, http2: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let paused = Recorder()
        nonisolated(unsafe) let raw = client.raw
        paused.onResponse = {
            // on_response has no task, and could in theory come before start sets it
            while paused.task == 0 { usleep(100) }
            gab_client_pause_response(raw, paused.task, true)
        }
        client.start(tls.url("/bytes/500000"), recorder: paused)
        let deadline = Date().addingTimeInterval(5)
        while paused.events.isEmpty && Date() < deadline { usleep(1000) }   // paused from here on
        let other = client.fetch(tls.url("/bytes/1000"))
        #expect(other.error == GAB_OK && other.httpVersion == 20)
        #expect(other.body == pattern(1000))
        #expect(tls.connections == 1)
        #expect(paused.body.isEmpty && paused.completions == 0)
        gab_client_pause_response(client.raw, paused.task, false)
        #expect(paused.wait() && paused.error == GAB_OK, "\(paused.message)")
        #expect(paused.body == pattern(500_000))
    }

    @Test func pauseIsRefusedForUnknownOrFinishedTasks() {
        #expect(!gab_client_pause_response(client.raw, 0, true))
        #expect(!gab_client_pause_response(client.raw, 999_999, true))
        let r = client.fetch(server.url("/get"))
        #expect(!gab_client_pause_response(client.raw, r.task, true))
    }
}

