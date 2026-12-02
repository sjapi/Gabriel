import CUINet
import Foundation
import Testing

@Suite(.serialized) struct ConcurrencyTests {
    let server = TestServer()

    @Test func manyParallelRequestsComplete() {
        let client = Client()
        let recorders = (0..<50).map { i in client.start(server.url(i % 2 == 0 ? "/delay/50" : "/bytes/\(1000 + i)")) }
        for (i, r) in recorders.enumerated() {
            #expect(r.wait(30))
            #expect(r.error == CN_OK)
            if i % 2 == 1 { #expect(r.body == pattern(1000 + i)) }
        }
    }

    @Test func callbacksNeverOverlap() {
        Recorder.activeLock.withLock { Recorder.overlaps = 0 }
        let client = Client()
        let recorders = (0..<20).map { _ in client.start(server.url("/stream/5")) }
        for r in recorders { #expect(r.wait(30)) }
        #expect(Recorder.activeLock.withLock { Recorder.overlaps } == 0)
    }

    @Test func requestsCanStartFromManyThreads() {
        let client = Client()
        let lock = NSLock()
        nonisolated(unsafe) var recorders: [Recorder] = []
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            let r = client.start(server.url("/get"))
            lock.withLock { recorders.append(r) }
        }
        for r in recorders { #expect(r.wait() && r.error == CN_OK) }
        #expect(recorders.count == 16)
    }

    @Test func sequentialRequestsReuseTheConnection() {
        let client = Client()
        var reused: [Bool] = []
        for _ in 0..<5 { reused.append(client.fetch(server.url("/get")).metrics.reused_connection) }
        #expect(reused == [false, true, true, true, true])
        #expect(server.connections == 1)
    }

    @Test func connectionsPerHostAreLimited() {
        let client = Client { $0.max_connections_per_host = 2 }
        let recorders = (0..<8).map { _ in client.start(server.url("/delay/100")) }
        for r in recorders { #expect(r.wait() && r.error == CN_OK) }
        #expect(server.connections <= 2)
    }
}
