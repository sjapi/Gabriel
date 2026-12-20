import CGabriel
import Foundation
import Testing

/// A temporary file holding `data`, removed when the value is released.
final class TempFile {
    let path: String
    init(_ data: Data) {
        path = NSTemporaryDirectory() + "gabriel-upload-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: path, contents: data)
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }
}

@Suite struct UploadTests {
    let server = TestServer()
    let client = Client()

    @Test(arguments: ["POST", "PUT", "PATCH"])
    func fileBodyIsSent(method: String) {
        let data = pattern(3 << 20)   // larger than curl's 64 KB upload buffer and its 1 MB Expect threshold
        let file = TempFile(data)
        let r = client.fetch(server.url("/echo"), method: method, headers: [("Content-Type", "video/mp4")],
                             bodyFile: file.path)
        #expect(r.error == GAB_OK && r.status == 200)
        #expect(r.body == data)
        #expect(r.header("Content-Type") == ["video/mp4"])
        #expect(r.metrics.bytes_sent == UInt64(data.count))
    }

    @Test func emptyFileSendsAnEmptyBody() {
        let file = TempFile(Data())
        let r = client.fetch(server.url("/echo"), method: "PUT", bodyFile: file.path)
        #expect(r.error == GAB_OK && r.status == 200 && r.body.isEmpty)
    }

    @Test func fileBodyIsSentOverHTTP2() {
        let tls = TestServer(tls: true, http2: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let data = pattern(1 << 20)
        let file = TempFile(data)
        let r = client.fetch(tls.url("/echo"), method: "POST", bodyFile: file.path)
        #expect(r.error == GAB_OK && r.httpVersion == 20)
        #expect(r.body == data)
    }

    @Test func missingFileOrBothBodiesAreRefused() {
        let missing = client.start(server.url("/echo"), method: "POST", bodyFile: "/no/such/file")
        #expect(missing.task == 0)
        let directory = client.start(server.url("/echo"), method: "POST", bodyFile: NSTemporaryDirectory())
        #expect(directory.task == 0)
        let file = TempFile(Data("x".utf8))
        let both = client.start(server.url("/echo"), method: "POST", body: Data("y".utf8), bodyFile: file.path)
        #expect(both.task == 0)
        let head = client.start(server.url("/echo"), method: "HEAD", bodyFile: file.path)
        #expect(head.task == 0)
        let fifo = NSTemporaryDirectory() + "gabriel-fifo-\(UUID().uuidString)"
        #expect(mkfifo(fifo, 0o600) == 0)
        defer { unlink(fifo) }
        let pipe = client.start(server.url("/echo"), method: "POST", bodyFile: fifo)   // returns, refused
        #expect(pipe.task == 0)
    }

    @Test func fileIsSentAgainFromItsStartAfterA307() {
        let data = pattern(200_000)
        let file = TempFile(data)
        let target = server.url("/echo")
        let r = client.fetch(server.url("/redirect-code/307?\(target)"), method: "POST", bodyFile: file.path)
        #expect(r.error == GAB_OK && r.status == 200)
        #expect(r.body == data)
    }

    @Test func fileIsDroppedAfterA303() {
        let file = TempFile(pattern(100_000))
        let r = client.fetch(server.url("/redirect-code/303?\(server.url("/method"))"), method: "POST",
                             bodyFile: file.path)
        #expect(r.error == GAB_OK && r.text == "GET")
    }

    @Test func progressGrowsToTheWholeBody() {
        let data = pattern(2 << 20)
        let file = TempFile(data)
        let recorder = Recorder(progress: true)
        let r = client.fetch(server.url("/echo"), method: "POST", bodyFile: file.path, recorder: recorder)
        #expect(r.error == GAB_OK)
        let progress = recorder.progress
        #expect(progress.count > 1)
        #expect(progress.allSatisfy { $0.total == UInt64(data.count) })
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $0.sent < $1.sent })
        #expect(progress.last?.sent == UInt64(data.count))
    }

    @Test func progressIsReportedForAMemoryBodyToo() {
        let data = pattern(500_000)
        let recorder = Recorder(progress: true)
        let r = client.fetch(server.url("/echo"), method: "POST", body: data, recorder: recorder)
        #expect(r.error == GAB_OK && r.body == data)
        #expect(recorder.progress.last.map { $0.sent == $0.total && $0.total == UInt64(data.count) } == true)
    }

    @Test func progressStartsAgainAfterARedirectThatResendsTheBody() {
        let data = pattern(300_000)
        let file = TempFile(data)
        let recorder = Recorder(progress: true)
        let r = client.fetch(server.url("/redirect-code/308?\(server.url("/echo"))"), method: "PUT",
                             bodyFile: file.path, recorder: recorder)
        #expect(r.error == GAB_OK && r.body == data)
        let sent = recorder.progress.map(\.sent)
        #expect(sent.filter { $0 == UInt64(data.count) }.count == 2, "\(sent)")
    }

    @Test func aFileThatGetsShorterWhileSentFailsWithInternal() {
        let file = TempFile(pattern(16 << 20))
        let recorder = Recorder(progress: true)
        let path = file.path
        recorder.onProgress = { _ in truncate(path, 0) }   // after the first bytes, long before the last
        let r = client.fetch(server.url("/echo"), method: "POST", bodyFile: file.path, recorder: recorder)
        #expect(r.error == GAB_ERR_INTERNAL)
        #expect(r.message == "could not read the body file: it got shorter while it was sent")
        #expect(r.completions == 1)
    }

    @Test func aFileThatCannotBeReadFailsWithInternal() {
        let file = TempFile(pattern(16 << 20))
        let recorder = Recorder(progress: true)
        let path = file.path
        let once = NSLock()
        nonisolated(unsafe) var swapped = false
        recorder.onProgress = { _ in
            once.withLock {
                guard !swapped else { return }
                swapped = true
                // puts a directory in place of the client's descriptor of the file: pread fails with EISDIR
                let directory = open(NSTemporaryDirectory(), O_RDONLY)
                for fd in 0..<getdtablesize() where fd != directory {
                    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                    if fcntl(fd, F_GETPATH, &buffer) == 0,
                       String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        .hasSuffix((path as NSString).lastPathComponent) {
                        dup2(directory, fd)
                    }
                }
                close(directory)
            }
        }
        let r = client.fetch(server.url("/echo"), method: "POST", bodyFile: file.path, recorder: recorder)
        #expect(r.error == GAB_ERR_INTERNAL)
        #expect(r.message == "could not read the body file: Is a directory", "\(r.message)")
        #expect(r.completions == 1)
    }

    @Test func progressStartsAgainWhenCurlSendsTheFileAgain() {
        // REFUSED_STREAM after the whole body: curl rewinds the file and sends it again
        let tls = TestServer(tls: true, http2: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let data = pattern(300_000)
        let file = TempFile(data)
        let recorder = Recorder(progress: true)
        let r = client.fetch(tls.url("/h2/refuse/10/1"), method: "POST", bodyFile: file.path, recorder: recorder)
        #expect(r.error == GAB_OK && r.text.hasPrefix("attempt 2: "), "\(r.message)")
        let sent = recorder.progress.map(\.sent)
        #expect(sent.filter { $0 == UInt64(data.count) }.count == 2, "\(sent)")
        let memory = Recorder(progress: true)
        let m = client.fetch(tls.url("/h2/refuse/11/1"), method: "POST", body: data, recorder: memory)
        #expect(m.error == GAB_OK && m.text.hasPrefix("attempt 2: "), "\(m.message)")
        let memorySent = memory.progress.map(\.sent)
        #expect(memorySent.filter { $0 == UInt64(data.count) }.count == 2, "\(memorySent)")
    }

    @Test func noProgressWithoutABody() {
        let recorder = Recorder(progress: true)
        let r = client.fetch(server.url("/get"), recorder: recorder)
        #expect(r.error == GAB_OK && recorder.progress.isEmpty)
    }

    @Test func webSocketRefusesAFileBody() {
        let file = TempFile(Data("x".utf8))
        let id = file.path.withCString { path in
            server.url("/ws").withCString { url in
                var request = gab_request_make("GET", url)
                request.body_file = path
                var callbacks = gab_ws_callbacks()
                return gab_ws_open(client.raw, &request, &callbacks)
            }
        }
        #expect(id == 0)
    }
}
