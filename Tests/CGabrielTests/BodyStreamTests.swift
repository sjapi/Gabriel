import CGabriel
import Foundation
import Testing

/// Writes a body_stream body as curl asks for it (on_body_wanted), one piece at a time, on a
/// queue of its own like an asynchronous producer.
final class BodyWriter: @unchecked Sendable {
    let data: Data
    let piece: Int
    let trailers: [(String, String)]
    private let queue = DispatchQueue(label: "BodyWriter")
    private let lock = NSLock()
    private var _refused = 0

    /// Writes and ends the client refused.
    var refused: Int { lock.withLock { _refused } }

    init(_ data: Data, piece: Int = 16384, trailers: [(String, String)] = []) {
        self.data = data
        self.piece = piece
        self.trailers = trailers
    }

    /// Sets up `recorder` to write this body; start the request with it afterwards.
    func attach(to client: Client, _ recorder: Recorder) -> Recorder {
        nonisolated(unsafe) let raw = client.raw
        // the task passed, not recorder.task: the first call can come before the start returns
        recorder.onBodyWanted = { task, offset in self.queue.async { self.write(raw, task, from: offset) } }
        return recorder
    }

    private func write(_ client: OpaquePointer, _ task: gab_task, from offset: UInt64) {
        let start = Int(offset)
        let ok: Bool
        if start < data.count {
            let piece = data[start..<min(start + self.piece, data.count)]
            ok = piece.withUnsafeBytes { gab_client_write_body(client, task, offset, $0.baseAddress, $0.count) }
        } else {
            let names = trailers.map { strdup($0.0)! }, values = trailers.map { strdup($0.1)! }
            defer { (names + values).forEach { free($0) } }
            let fields = zip(names, values).map { gab_header(name: $0, value: $1) }
            ok = gab_client_end_body(client, task, offset, fields, fields.count)
        }
        if !ok { lock.withLock { _refused += 1 } }
    }
}

@Suite struct BodyStreamTests {
    let server = TestServer()
    let client = Client()

    private func send(_ writer: BodyWriter, to url: String, client: Client? = nil, method: String = "POST",
                      known: Bool = false) -> Recorder {
        let client = client ?? self.client
        let r = client.start(url, method: method, bodyStream: true, bodyLength: known ? writer.data.count : 0,
                             recorder: writer.attach(to: client, Recorder()))
        #expect(r.wait(), "request did not complete")
        return r
    }

    @Test func bodyOfUnknownLengthIsSentChunked() {
        let data = pattern(300_000)
        let r = send(BodyWriter(data), to: server.url("/echo"))
        #expect(r.error == GAB_OK && r.status == 200, "\(r.message)")
        #expect(r.body == data)
        #expect(r.metrics.bytes_sent > UInt64(data.count))   // with the chunk framing
        let headers = send(BodyWriter(Data("hello".utf8)), to: server.url("/headers")).text
        #expect(headers.contains("Transfer-Encoding: chunked"))
        #expect(!headers.contains("Content-Length") && !headers.contains("Expect"))
    }

    @Test func bodyOfKnownLengthSendsContentLength() {
        let data = pattern(200_000)
        let r = send(BodyWriter(data), to: server.url("/echo"), method: "PUT", known: true)
        #expect(r.error == GAB_OK && r.body == data, "\(r.message)")
        #expect(r.metrics.bytes_sent == UInt64(data.count))
        let headers = send(BodyWriter(data), to: server.url("/headers"), known: true).text
        #expect(headers.contains("Content-Length: 200000"))
        #expect(!headers.contains("Transfer-Encoding") && !headers.contains("Expect"))
    }

    @Test func emptyBodyEndsAtOnce() {
        let r = send(BodyWriter(Data()), to: server.url("/echo"))
        #expect(r.error == GAB_OK && r.status == 200 && r.body.isEmpty)
        #expect(r.wanted == [0])
    }

    @Test func eachWriteIsAskedForOnceTheOneBeforeIsTaken() {
        let writer = BodyWriter(pattern(100_000), piece: 1000)
        let r = send(writer, to: server.url("/echo"))
        #expect(r.error == GAB_OK && r.body == writer.data)
        #expect(r.wanted == Array(stride(from: 0, through: 100_000, by: 1000)))
        #expect(writer.refused == 0)
    }

    @Test func trailersFollowAChunkedBody() {
        let writer = BodyWriter(Data("hello".utf8), trailers: [("X-Checksum", "abc"), ("X-Two", "2")])
        let r = send(writer, to: server.url("/echo-trailers"))
        #expect(r.error == GAB_OK, "\(r.message)")
        #expect(r.text == "X-Checksum: abc\r\nX-Two: 2\r\n")
    }

    @Test func trailersThatCannotBeSentFailTheRequest() {
        let tls = TestServer(tls: true, http2: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let r = send(BodyWriter(Data("hello".utf8), trailers: [("X-Checksum", "abc")]), to: tls.url("/echo"),
                     client: client)
        #expect(r.error == GAB_ERR_SEND && r.httpVersion == 20)
        #expect(r.message.contains("trailers"))
    }

    /// Ends the body with a trailer after the head of an /early response has stopped the upload,
    /// and before its body, which comes 1 s after the head: as the response is delivered (with
    /// the first byte of its body), or for a redirect, which is not delivered, 100 ms after the
    /// first on_body_wanted.
    private func endAfterTheHead(_ url: String, redirect: Bool) -> (Recorder, accepted: Bool) {
        let r = Recorder()
        nonisolated(unsafe) let raw = client.raw
        let lock = NSLock(), ended = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var accepted = false
        nonisolated(unsafe) var bodyTask: gab_task = 0   // on_response has no task; on_body_wanted comes first
        @Sendable func end(_ task: gab_task) {
            "X-Checksum".withCString { name in
                "abc".withCString { value in
                    var trailer = gab_header(name: name, value: value)
                    let ok = gab_client_end_body(raw, task, 0, &trailer, 1)
                    lock.withLock { accepted = ok }
                }
            }
            ended.signal()
        }
        r.onBodyWanted = { wantedTask, offset in
            lock.withLock { bodyTask = wantedTask }
            guard redirect, offset == 0 else { return }
            // a thread of its own: the tests running in parallel can keep the global queues busy
            Thread.detachNewThread {
                usleep(100_000)
                end(wantedTask)
            }
        }
        r.onResponse = { if !redirect { end(lock.withLock { bodyTask }) } }
        client.start(url, method: "POST", bodyStream: true, recorder: r)
        #expect(r.wait(), "request did not complete")
        #expect(ended.wait(timeout: .now() + 5) == .success)
        return (r, lock.withLock { accepted })
    }

    @Test func aResponseBeforeTheEndOfTheBodyIsNotATrailerError() {
        let (r, accepted) = endAfterTheHead(server.url("/early/413"), redirect: false)
        #expect(accepted)
        #expect(r.error == GAB_OK && r.status == 413 && r.text == "early", "\(r.message)")
    }

    /// Curl alone goes on sending after an early 2xx, and waits for the body until the timeout.
    @Test(arguments: [0, 1000]) func aCompleteResponseEndsTheRequestBeforeItsBody(length: Int) {
        let r = Recorder()   // never writes
        r.onBodyWanted = { _, _ in }
        client.start(server.url("/early/200"), method: "POST", bodyStream: true, bodyLength: length, timeout: 8, recorder: r)
        #expect(r.wait() && r.error == GAB_OK, "\(r.message)")
        #expect(r.status == 200 && r.text == "early" && r.completions == 1)
        // that connection still owes the server a body: it is not used again
        let next = client.fetch(server.url("/get"))
        #expect(next.error == GAB_OK && !next.metrics.reused_connection && server.connections == 2)
    }

    @Test func anEarlyResponseWithoutABodyEndsTheRequest() {
        let r = Recorder()
        r.onBodyWanted = { _, _ in }
        client.start(server.url("/early/204"), method: "POST", bodyStream: true, timeout: 8, recorder: r)
        #expect(r.wait() && r.error == GAB_OK && r.status == 204 && r.body.isEmpty, "\(r.message)")
    }

    @Test func aPausedEarlyResponseIsDeliveredBeforeItEndsTheRequest() {
        let r = Recorder()
        nonisolated(unsafe) let raw = client.raw
        r.onBodyWanted = { _, _ in }
        r.onResponse = {
            while r.task == 0 { usleep(100) }
            gab_client_pause_response(raw, r.task, true)
        }
        client.start(server.url("/early/200"), method: "POST", bodyStream: true, recorder: r)
        let deadline = Date().addingTimeInterval(5)
        while r.events.isEmpty && Date() < deadline { usleep(1000) }   // paused from here on
        #expect(!r.wait(0.3))
        #expect(r.events == ["response"])
        gab_client_pause_response(client.raw, r.task, false)
        #expect(r.wait() && r.error == GAB_OK && r.text == "early", "\(r.message)")
    }

    @Test func trailersOfABodyDroppedByA303AreDroppedToo() {
        let (r, accepted) = endAfterTheHead(server.url("/early/303"), redirect: true)
        #expect(accepted)
        #expect(r.error == GAB_OK && r.text == "GET" && r.metrics.redirects == 1, "\(r.message)")
    }

    @Test func bodyIsSentOverHTTP2() {
        let tls = TestServer(tls: true, http2: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let data = pattern(500_000)
        let r = send(BodyWriter(data), to: tls.url("/echo"), client: client)
        #expect(r.error == GAB_OK && r.httpVersion == 20 && r.body == data, "\(r.message)")
    }

    @Test func bodyIsWrittenAgainAfterA307() {
        let writer = BodyWriter(pattern(50_000))
        let r = send(writer, to: server.url("/redirect-code/307?\(server.url("/echo"))"))
        #expect(r.error == GAB_OK && r.status == 200 && r.metrics.redirects == 1)
        #expect(r.body == writer.data)
        #expect(r.wanted.filter { $0 == 0 }.count == 2)
    }

    @Test func bodyIsDroppedAfterA303() {
        let writer = BodyWriter(pattern(50_000), piece: 1000)
        let r = send(writer, to: server.url("/redirect-code/303?\(server.url("/method"))"))
        #expect(r.error == GAB_OK && r.text == "GET")
        #expect(writer.refused == 0)
    }

    @Test func bodyIsWrittenAgainWhenCurlSendsTheRequestAgain() {
        let tls = TestServer(tls: true, http2: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let writer = BodyWriter(Data("streamed".utf8))
        let r = send(writer, to: tls.url("/h2/refuse/41/1"), client: client)   // REFUSED_STREAM once
        #expect(r.error == GAB_OK && r.text == "attempt 2: streamed", "\(r.message)")
        #expect(r.wanted.filter { $0 == 0 }.count == 2)
    }

    @Test func requestsThatCannotStreamAreRefused() {
        let wanting = Recorder()
        wanting.onBodyWanted = { _, _ in }
        #expect(client.start(server.url("/echo"), method: "HEAD", bodyStream: true, recorder: wanting).task == 0)
        #expect(client.start(server.url("/echo"), method: "POST", body: Data("x".utf8), bodyStream: true,
                             recorder: wanting).task == 0)
        #expect(client.start(server.url("/echo"), method: "POST", bodyStream: true).task == 0)   // no on_body_wanted
    }

    @Test func headersThatContradictTheBodysFramingAreRefused() {
        func task(_ headers: [(String, String)], length: Int) -> gab_task {
            let r = Recorder()
            r.onBodyWanted = { _, _ in }
            client.start(server.url("/hang"), method: "POST", headers: headers, bodyStream: true, bodyLength: length,
                         recorder: r)
            gab_client_cancel(client.raw, r.task)
            return r.task
        }
        #expect(task([("Content-Length", "5")], length: 0) == 0)    // next to chunks
        #expect(task([("content-length", "0")], length: 0) == 0)
        #expect(task([("Transfer-Encoding", "chunked")], length: 0) == 0)
        #expect(task([("Transfer-Encoding", "chunked")], length: 5) == 0)
        for wrong in ["3", "50", "+5", "05", "5, 5", "5 5", "x"] {
            #expect(task([("Content-Length", wrong)], length: 5) == 0, "\(wrong)")
        }
        #expect(task([("Content-Length", "5"), ("Content-Length", "5")], length: 5) == 0)
        #expect(task([("Content-Length", " 5 ")], length: 5) != 0)
    }

    @Test func writesAreCheckedAgainstTheBodySoFar() {
        let r = Recorder()
        r.onBodyWanted = { _, _ in }
        client.start(server.url("/hang"), method: "POST", bodyStream: true, bodyLength: 10, recorder: r)
        let raw = client.raw, task = r.task
        func write(_ offset: UInt64, _ text: String) -> Bool {
            Array(text.utf8).withUnsafeBytes { gab_client_write_body(raw, task, offset, $0.baseAddress, $0.count) }
        }
        #expect(!write(1, "abc"))                 // a gap after the 0 bytes written
        #expect(write(0, "abc"))
        #expect(write(0, "abc"))                  // all of it written already: skipped
        #expect(write(2, "cde"))                  // "de" added
        #expect(!write(5, "fghijk"))              // beyond the 10 bytes of body_length
        #expect(!gab_client_end_body(raw, task, 5, nil, 0))   // short of body_length
        #expect(write(5, "fghij"))
        var trailer = gab_header(name: "X-A", value: "1")
        #expect(!gab_client_end_body(raw, task, 10, &trailer, 1))   // trailers need an unknown length
        #expect(!gab_client_end_body(raw, task, 9, nil, 0))
        #expect(gab_client_end_body(raw, task, 10, nil, 0))
        #expect(!gab_client_end_body(raw, task, 10, nil, 0))
        #expect(!write(10, "x"))
        #expect(!write(0, "a"))                   // ended: nothing more, not even old bytes
        gab_client_cancel(raw, task)
        #expect(r.wait() && r.error == GAB_ERR_CANCELLED)
        #expect(!write(0, "a") && !gab_client_end_body(raw, task, 0, nil, 0))
        #expect(!gab_client_write_body(raw, client.fetch(server.url("/get")).task, 0, nil, 0))
    }

    @Test func invalidTrailersAreRefused() {
        let r = Recorder()
        r.onBodyWanted = { _, _ in }
        client.start(server.url("/hang"), method: "POST", bodyStream: true, recorder: r)
        for (name, value) in [("Bad Name", "1"), ("X-A", "line\r\nbreak"), ("", "1")] {
            name.withCString { n in
                value.withCString { v in
                    var trailer = gab_header(name: n, value: v)
                    #expect(!gab_client_end_body(client.raw, r.task, 0, &trailer, 1))
                }
            }
        }
        #expect(gab_client_end_body(client.raw, r.task, 0, nil, 0))
        gab_client_cancel(client.raw, r.task)
        #expect(r.wait())
    }

    @Test func waitingForTheBodyTimesOutOrIsCancelled() {
        let idle = Recorder()
        idle.onBodyWanted = { _, _ in }
        client.start(server.url("/echo"), method: "POST", bodyStream: true, timeout: 0.5, recorder: idle)
        #expect(idle.wait() && idle.error == GAB_ERR_TIMEOUT)
        #expect(idle.wanted == [0])
        let cancelled = Recorder()
        cancelled.onBodyWanted = { _, _ in }
        client.start(server.url("/echo"), method: "POST", bodyStream: true, recorder: cancelled)
        usleep(100_000)
        gab_client_cancel(client.raw, cancelled.task)
        #expect(cancelled.wait() && cancelled.error == GAB_ERR_CANCELLED)
    }
}
