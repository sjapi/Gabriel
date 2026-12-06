import CGabriel
import Foundation
import Testing

@Suite struct CancellationTests {
    let server = TestServer()

    @Test func cancelStopsARunningRequest() {
        let client = Client()
        // /hang never answers, so only the cancel can end the request before its 60 s timeout
        let r = client.start(server.url("/hang"), timeout: 60)
        #expect(eventually { server.connections == 1 })   // the request is under way
        let started = Date()
        #expect(gab_client_cancel(client.raw, r.task))
        #expect(r.wait(20))
        #expect(r.error == GAB_ERR_CANCELLED)
        #expect(r.completions == 1)
        #expect(Date().timeIntervalSince(started) < 20)
    }

    @Test func cancelImmediatelyAfterStart() {
        let client = Client()
        let r = client.start(server.url("/hang"))
        #expect(gab_client_cancel(client.raw, r.task))
        #expect(r.wait())
        #expect(r.error == GAB_ERR_CANCELLED)
    }

    @Test func cancelUnknownOrFinishedTaskReturnsFalse() {
        let client = Client()
        #expect(!gab_client_cancel(client.raw, 0))
        #expect(!gab_client_cancel(client.raw, 123_456))
        let r = client.fetch(server.url("/get"))
        usleep(20_000)
        #expect(!gab_client_cancel(client.raw, r.task))
        #expect(r.completions == 1)
    }

    @Test func destroyingClientCancelsInFlightRequests() {
        var recorders: [Recorder] = []
        do {
            let client = Client()
            for _ in 0..<5 { recorders.append(client.start(server.url("/hang"))) }
            usleep(100_000)
        } // client destroyed here
        for r in recorders {
            #expect(r.completions == 1)
            #expect(r.error == GAB_ERR_CANCELLED)
        }
    }

    @Test func otherRequestsContinueAfterACancel() {
        let client = Client()
        let slow = client.start(server.url("/hang"))
        let fast = client.start(server.url("/delay/100"))
        gab_client_cancel(client.raw, slow.task)
        #expect(fast.wait())
        #expect(fast.error == GAB_OK && fast.text == "ok")
        #expect(slow.wait())
        #expect(slow.error == GAB_ERR_CANCELLED)
    }

    @Test func taskIDsAreUnique() {
        let client = Client()
        let ids = (0..<20).map { _ in client.start(server.url("/get")).task }
        #expect(Set(ids).count == 20)
        #expect(!ids.contains(0))
    }
}
