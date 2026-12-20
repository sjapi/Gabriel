import GabrielNet
import Foundation
import Testing

/// Records upload progress calls, which arrive on the network thread.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(sent: Int64, total: Int64)] = []
    func add(_ sent: Int64, _ total: Int64) { lock.withLock { items.append((sent, total)) } }
    var calls: [(sent: Int64, total: Int64)] { lock.withLock { items } }
}

func temporaryFile(_ data: Data) throws -> URL {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("gabriel-\(UUID().uuidString).bin")
    try data.write(to: file)
    return file
}

@Suite struct FileUploadTests {
    let server = Server()

    @Test func uploadSendsTheFileAndReportsProgress() async throws {
        let data = pattern(2 << 20)
        let file = try temporaryFile(data)
        defer { try? FileManager.default.removeItem(at: file) }
        let log = ProgressLog()
        let api = Gabriel(baseURL: server.url("/"))
        let response = try await api.upload("echo", body: .file(file, contentType: "video/mp4")) { log.add($0, $1) }
        #expect(response.body == data)
        #expect(response.value(forHeader: "Content-Type") == "video/mp4")
        let calls = log.calls
        #expect(calls.count > 1)
        #expect(calls.allSatisfy { $0.total == Int64(data.count) })
        #expect(zip(calls, calls.dropFirst()).allSatisfy { $0.sent < $1.sent })
        #expect(calls.last?.sent == Int64(data.count))
    }

    @Test func uploadTakesAnyMethodAndABodyInMemory() async throws {
        let log = ProgressLog()
        let api = Gabriel(baseURL: server.url("/"))
        let response = try await api.upload("method", method: .put, body: .data(pattern(100_000))) { log.add($0, $1) }
        #expect(response.text == "PUT")
        #expect(log.calls.last.map { $0.sent == 100_000 && $0.total == 100_000 } == true)
    }

    @Test func fileBodyWorksWithEveryVerb() async throws {
        let file = try temporaryFile(Data("hello".utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        let api = Gabriel(baseURL: server.url("/"))
        #expect(try await api.put("echo", body: .file(file, contentType: "text/plain")).text == "hello")
    }

    @Test func aRetriedUploadSendsTheFileAgainAndStartsProgressAgain() async throws {
        let data = pattern(300_000)
        let file = try temporaryFile(data)
        defer { try? FileManager.default.removeItem(at: file) }
        let log = ProgressLog()
        let api = Gabriel(baseURL: server.url("/")) { $0.retry = Gabriel.Retry(baseDelay: 0.01) }
        let response = try await api.upload("flaky/5/1", method: .put, body: .file(file)) { log.add($0, $1) }
        #expect(response.text == "attempt 2")
        #expect(log.calls.filter { $0.sent == Int64(data.count) }.count == 2)
    }

    @Test func lowLevelRequestSendsABodyFile() async throws {
        let data = pattern(500_000)
        let file = try temporaryFile(data)
        defer { try? FileManager.default.removeItem(at: file) }
        var request = Gabriel.Request(method: .post, url: server.url("/echo"))
        request.bodyFile = file
        let log = ProgressLog()
        let response = try await Gabriel().data(for: request) { log.add($0, $1) }
        #expect(response.body == data)
        #expect(response.metrics.bytesSent == UInt64(data.count))
        #expect(log.calls.last?.sent == Int64(data.count))
    }

    @Test func aFileThatGetsShorterWhileSentThrowsInternalNotCancellation() async throws {
        let file = try temporaryFile(pattern(16 << 20))
        defer { try? FileManager.default.removeItem(at: file) }
        let path = file.path
        let api = Gabriel(baseURL: server.url("/"))
        await #expect { try await api.upload("echo", body: .file(file)) { _, _ in truncate(path, 0) } } throws: {
            ($0 as? Gabriel.Error)?.kind == .internal
                && ($0 as? Gabriel.Error)?.message == "could not read the body file: it got shorter while it was sent"
        }
    }

    @Test func unreadableFileOrTwoBodiesThrowInvalidArgument() async throws {
        let stubbed = Gabriel(baseURL: server.url("/")) { $0.transport = { _ in Gabriel.Response() } }
        let missing = URL(fileURLWithPath: "/no/such/file")
        await #expect { try await stubbed.post("echo", body: .file(missing)) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
        await #expect { try await stubbed.post("echo", body: .file(FileManager.default.temporaryDirectory)) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
        let file = try temporaryFile(Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect { try await stubbed.send(.head, "echo", body: .file(file)) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
        let fifo = FileManager.default.temporaryDirectory.appendingPathComponent("gabriel-fifo-\(UUID().uuidString)")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        defer { unlink(fifo.path) }
        await #expect { try await stubbed.post("echo", body: .file(fifo)) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
        var both = Gabriel.Request(method: .post, url: server.url("/echo"), body: Data("y".utf8))
        both.bodyFile = file
        await #expect { try await Gabriel().data(for: both) } throws: { ($0 as? Gabriel.Error)?.kind == .invalidArgument }
    }
}
