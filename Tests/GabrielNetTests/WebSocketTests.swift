import GabrielNet
import GabrielTestSupport
import Foundation
import Testing

extension Server {
    /// /ws connections the server has open right now.
    var webSocketsOpen: Int32 { ts_server_ws_open(raw) }
    /// Status code of the last CLOSE frame the server received.
    var lastCloseCode: Int32 { ts_server_ws_close_code(raw) }
    /// PING frames the server received.
    var pings: UInt32 { ts_server_ws_pings(raw) }
}

@Suite struct WebSocketAPITests {
    let server = Server()

    @Test func echoesTextAndData() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let socket = try await api.webSocket("ws")
        #expect(socket.response.status == 101)
        try await socket.send("hello")
        try await socket.send(Data([1, 2, 3]))
        try await socket.send("")
        var received: [Gabriel.WebSocket.Message] = []
        for try await message in socket.messages {
            received.append(message)
            if received.count == 3 { break }
        }
        #expect(received == [.text("hello"), .data(Data([1, 2, 3])), .text("")])
        await socket.close()
        #expect(socket.closeCode == 1000)
        #expect(server.lastCloseCode == 1000)
        for try await _ in socket.messages { Issue.record("no messages after close") }
    }

    @Test func closeWithCodeAndReasonEndsTheStream() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let socket = try await api.webSocket("ws")
        let reader = Task {
            var count = 0
            for try await _ in socket.messages { count += 1 }
            return count
        }
        try await socket.send("one")
        try await socket.close(code: 4001, reason: "done")
        #expect(try await reader.value == 1)
        #expect(socket.closeCode == 4001)
        #expect(server.lastCloseCode == 4001)
        await #expect(throws: Gabriel.Error.self) { try await socket.send("late") }
    }

    @Test(arguments: [("X-A", "a\r\nX-Injected: yes"), ("X-A", "a\0b"), ("X A", "a")])
    func headersThatWouldInjectAreRefused(name: String, value: String) async throws {
        let api = Gabriel(baseURL: server.url("/"))
        await #expect { try await api.webSocket("ws", headers: [name: value]) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
        #expect(server.webSocketsOpen == 0)
    }

    @Test func aBodyFileIsRefusedBeforeAnythingIsSent() async throws {
        var request = Gabriel.Request(method: .get, url: server.url("/ws"))
        request.bodyFile = URL(fileURLWithPath: "/no/such/file")   // refused for being there, not for being missing
        await #expect { try await Gabriel().webSocket(for: request) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
                && ($0 as? Gabriel.Error)?.message == "a WebSocket cannot send a body file"
        }
        #expect(server.connections == 0)
    }

    @Test func invalidCloseCodeThrowsAndKeepsTheSocketOpen() async throws {
        let socket = try await Gabriel(baseURL: server.url("/")).webSocket("ws")
        for code in [999, 1005, 1006, 2000, 5000] {
            await #expect { try await socket.close(code: code) } throws: { ($0 as? Gabriel.Error)?.kind == .invalidArgument }
        }
        #expect(socket.closeCode == nil)
        try await socket.close(code: 4002, reason: "fine")
        #expect(socket.closeCode == 4002)
    }

    @Test func serverCloseEndsTheStreamNormally() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let socket = try await api.webSocket("ws", query: ["close": 4000])
        for try await message in socket.messages { Issue.record("unexpected \(message)") }
        #expect(socket.closeCode == 4000)
        #expect(socket.closeReason == "bye")
    }

    @Test func fragmentsArriveAsOneMessage() async throws {
        let socket = try await Gabriel(baseURL: server.url("/")).webSocket("ws?fragments")
        var iterator = socket.messages.makeAsyncIterator()
        #expect(try await iterator.next() == .text("Hello, fragmented wörld"))
    }

    @Test func oneMebibyteEachWay() async throws {
        let socket = try await Gabriel(baseURL: server.url("/")).webSocket("ws")
        let big = pattern(1 << 20)
        try await socket.send(big)
        var iterator = socket.messages.makeAsyncIterator()
        #expect(try await iterator.next() == .data(big))
    }

    @Test func firstWebSocketOnAnIdleHTTPClientConnectsAndEchoes() async throws {
        // the WebSocket multi handle is made only for the first WebSocket: the network
        // thread must pick it up while it waits on the HTTP multi alone
        let api = Gabriel(baseURL: server.url("/"))
        #expect(try await api.get("get").status == 200)
        try await Task.sleep(for: .milliseconds(300))   // the network thread is idle in curl_multi_poll
        let socket = try await api.webSocket("ws")
        #expect(socket.response.status == 101)
        try await socket.send("after http")
        var iterator = socket.messages.makeAsyncIterator()
        #expect(try await iterator.next() == .text("after http"))
        #expect(try await api.get("get").status == 200)   // HTTP still works with both multi handles
    }

    @Test func rejectedHandshakeThrowsTheStatus() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        await #expect { try await api.webSocket("ws-reject") } throws: { error in
            let error = error as? Gabriel.Error
            return error?.kind == .http && error?.status == 401
        }
    }

    @Test func defaultHeadersAndAuthAreSentWithTheHandshake() async throws {
        let api = Gabriel(baseURL: server.url("/")) {
            $0.headers = ["X-App": "1.0"]
            $0.auth = .bearer(token: { "t0k" })
            $0.onRequest = { $0.setValue("signed", forHeader: "X-Signature") }
        }
        let socket = try await api.webSocket("ws", query: ["headers": 1], headers: ["X-Call": "yes"])
        var iterator = socket.messages.makeAsyncIterator()
        guard case .text(let lines)? = try await iterator.next() else { Issue.record("no headers"); return }
        #expect(lines.contains("Authorization: Bearer t0k"))
        #expect(lines.contains("X-App: 1.0"))
        #expect(lines.contains("X-Call: yes"))
        #expect(lines.contains("X-Signature: signed"))
    }

    @Test func expiredTokenIsRefreshedOnce() async throws {
        let store = TokenStore("old")
        let api = Gabriel(baseURL: server.url("/")) {
            $0.auth = .bearer(token: { await store.token }, refresh: { await store.refresh(to: "good") })
        }
        let socket = try await api.webSocket("ws", query: ["auth": "good"])
        #expect(socket.response.status == 101)
        #expect(await store.refreshes == 1)
    }

    @Test func lowLevelRequestOverload() async throws {
        var request = Gabriel.Request(url: URL(string: server.url("/ws").absoluteString.replacingOccurrences(of: "http", with: "ws"))!)
        request.setValue("x", forHeader: "X-Test")
        let socket = try await Gabriel().webSocket(for: request)
        try await socket.send("low")
        var iterator = socket.messages.makeAsyncIterator()
        #expect(try await iterator.next() == .text("low"))
    }

    @Test func cancellingTheReadingTaskCancelsTheSocket() async throws {
        let socket = try await Gabriel(baseURL: server.url("/")).webSocket("ws")
        #expect(await eventually { server.webSocketsOpen == 1 })
        let reader = Task { for try await _ in socket.messages {} }
        try await Task.sleep(for: .milliseconds(50))
        reader.cancel()
        await #expect(throws: CancellationError.self) { try await reader.value }
        #expect(await eventually { server.webSocketsOpen == 0 })
        await #expect(throws: CancellationError.self) { try await socket.send("x") }
        #expect(server.lastCloseCode == 0, "no close handshake")
    }

    @Test func releasingTheSocketCancelsIt() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        do {
            let socket = try await api.webSocket("ws")
            try await socket.send("x")
            #expect(await eventually { server.webSocketsOpen == 1 })
        }
        #expect(await eventually { server.webSocketsOpen == 0 })
    }

    @Test func cancellingTheHandshakeThrowsCancellation() async throws {
        // /hang never answers, so the cancel comes first however slow the machine is
        let api = Gabriel(baseURL: server.url("/"))
        let opening = Task { try await api.webSocket("hang") }
        #expect(await eventually { server.connections == 1 })   // the handshake is under way
        let started = Date()
        opening.cancel()
        await #expect(throws: CancellationError.self) { try await opening.value }
        // well under the 60 s timeout that would otherwise end the handshake
        #expect(Date().timeIntervalSince(started) < 20)
    }

    @Test func timeoutCoversTheHandshake() async throws {
        let api = Gabriel(baseURL: server.url("/")) { $0.timeout = 0.3 }
        await #expect { try await api.webSocket("hang") } throws: { ($0 as? Gabriel.Error)?.kind == .timeout }
        let socket = try await api.webSocket("ws")
        try await Task.sleep(for: .milliseconds(500))
        try await socket.send("still open")
        var iterator = socket.messages.makeAsyncIterator()
        #expect(try await iterator.next() == .text("still open"))
    }

    @Test func concurrentSendsFromManyTasks() async throws {
        let socket = try await Gabriel(baseURL: server.url("/")).webSocket("ws")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for t in 0..<20 {
                group.addTask { for i in 0..<10 { try await socket.send("\(t)-\(i)") } }
            }
            try await group.waitForAll()
        }
        var seen = Set<String>()
        for try await message in socket.messages {
            if case .text(let text) = message { seen.insert(text) }
            if seen.count == 200 { break }
        }
        #expect(seen == Set((0..<20).flatMap { t in (0..<10).map { "\(t)-\($0)" } }))
    }

    @Test func missingPongFailsWithTimeout() async throws {
        let api = Gabriel(baseURL: server.url("/")) { $0.webSocketPingInterval = 0.2 }
        let socket = try await api.webSocket("ws?silent")
        await #expect { for try await _ in socket.messages {} } throws: { ($0 as? Gabriel.Error)?.kind == .timeout }
        #expect(socket.closeCode == 1006)
    }

    @Test func pingIntervalKeepsAnAnsweringSocketOpen() async throws {
        // each PONG is due one interval after its PING: keep that well above how long a
        // busy CI machine can leave the server's thread waiting
        let api = Gabriel(baseURL: server.url("/")) { $0.webSocketPingInterval = 1 }
        let socket = try await api.webSocket("ws")
        // the second PING goes out only after the first one's PONG arrived
        #expect(await eventually { server.pings >= 2 }, "PINGs reach the server")
        try await socket.send("alive")
        var iterator = socket.messages.makeAsyncIterator()
        #expect(try await iterator.next() == .text("alive"))
        #expect(socket.closeCode == nil, "\(socket.closeReason ?? "")")
    }
}
