import CGabriel
import GabrielTestSupport
import Foundation
import Testing

/// Records the callbacks of one WebSocket. Callbacks arrive on the client's network thread.
final class SocketRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let opened = DispatchSemaphore(value: 0)
    private let closed = DispatchSemaphore(value: 0)
    private let arrived = DispatchSemaphore(value: 0)

    var task: gab_task = 0
    private var _events: [String] = []
    private var _status: Int = 0
    private var _httpVersion: Int = 0
    private var _messages: [(type: gab_ws_type, data: Data)] = []
    private var _error: gab_error? = nil
    private var _code: Int = 0
    private var _reason: String = ""
    private var _closes: Int = 0

    // read under the lock: the callbacks write these on the network thread
    var events: [String] { lock.withLock { _events } }
    var status: Int { lock.withLock { _status } }
    var httpVersion: Int { lock.withLock { _httpVersion } }
    var messages: [(type: gab_ws_type, data: Data)] { lock.withLock { _messages } }
    var error: gab_error? { lock.withLock { _error } }
    var code: Int { lock.withLock { _code } }
    var reason: String { lock.withLock { _reason } }
    var closes: Int { lock.withLock { _closes } }

    var texts: [String] { lock.withLock { _messages.map { String(decoding: $0.data, as: UTF8.self) } } }
    var isClosed: Bool { lock.withLock { _closes > 0 } }

    func waitOpen(_ seconds: Double = 10) -> Bool { opened.wait(timeout: .now() + seconds) == .success }
    func waitClose(_ seconds: Double = 10) -> Bool { closed.wait(timeout: .now() + seconds) == .success }

    /// Waits until `count` messages arrived in total.
    func waitMessages(_ count: Int, _ seconds: Double = 10) -> Bool {
        let deadline = DispatchTime.now() + seconds
        while lock.withLock({ _messages.count < count && _closes == 0 }) {
            if arrived.wait(timeout: deadline) == .timedOut { return false }
        }
        return lock.withLock { _messages.count >= count }
    }

    var callbacks: gab_ws_callbacks {
        gab_ws_callbacks(
            context: Unmanaged.passUnretained(self).toOpaque(),
            on_open: { ctx, response in
                let r = Unmanaged<SocketRecorder>.fromOpaque(ctx!).takeUnretainedValue()
                r.lock.withLock {
                    r._events.append("open")
                    r._status = Int(response!.pointee.status)
                    r._httpVersion = Int(response!.pointee.http_version)
                }
                r.opened.signal()
            },
            on_message: { ctx, type, data, length in
                let r = Unmanaged<SocketRecorder>.fromOpaque(ctx!).takeUnretainedValue()
                let bytes = length == 0 ? Data() : Data(bytes: data!, count: length)
                r.lock.withLock {
                    if r._events.last != "message" { r._events.append("message") }
                    r._messages.append((type, bytes))
                }
                r.arrived.signal()
            },
            on_close: { ctx, error, code, reason in
                let r = Unmanaged<SocketRecorder>.fromOpaque(ctx!).takeUnretainedValue()
                r.lock.withLock {
                    r._events.append("close")
                    r._error = error
                    r._code = Int(code)
                    r._reason = reason.map { String(cString: $0) } ?? ""
                    r._closes += 1
                }
                r.closed.signal()
                r.arrived.signal()
            })
    }
}

extension Client {
    /// Opens a WebSocket and returns its recorder; nothing is waited for.
    @discardableResult
    func openSocket(_ url: String, headers: [(String, String)] = [], timeout: Double = 10) -> SocketRecorder {
        let recorder = SocketRecorder()
        retain(recorder)
        let names = headers.map { strdup($0.0)! }, values = headers.map { strdup($0.1)! }
        defer { (names + values).forEach { free($0) } }
        var cHeaders = zip(names, values).map { gab_header(name: $0, value: $1) }
        var callbacks = recorder.callbacks
        recorder.task = url.withCString { cURL in
            cHeaders.withUnsafeMutableBufferPointer { h in
                var request = gab_request_make("GET", cURL)
                request.timeout = timeout
                request.headers = UnsafePointer(h.baseAddress)
                request.header_count = h.count
                return gab_ws_open(raw, &request, &callbacks)
            }
        }
        return recorder
    }

    @discardableResult
    func send(_ socket: SocketRecorder, _ text: String) -> Bool {
        var text = text
        return text.withUTF8 { gab_ws_send(raw, socket.task, GAB_WS_TEXT, $0.baseAddress, $0.count) }
    }

    @discardableResult
    func send(_ socket: SocketRecorder, _ data: Data) -> Bool {
        data.withUnsafeBytes { gab_ws_send(raw, socket.task, GAB_WS_BINARY, $0.baseAddress, $0.count) }
    }

    @discardableResult
    func close(_ socket: SocketRecorder, code: Int32 = 0, reason: String? = nil) -> Bool {
        guard let reason else { return gab_ws_close(raw, socket.task, code, nil) }
        return gab_ws_close(raw, socket.task, code, reason)
    }
}

extension TestServer {
    func wsURL(_ path: String) -> String { url(path).replacingOccurrences(of: "http", with: "ws") }
    var webSocketsOpen: Int32 { ts_server_ws_open(raw) }
    var lastCloseCode: Int32 { ts_server_ws_close_code(raw) }
    var pongs: UInt32 { ts_server_ws_pongs(raw) }
    var pings: UInt32 { ts_server_ws_pings(raw) }
}

/// Polls until the condition holds or the time is up. The limit is generous: it only
/// matters when the test fails, and a busy CI machine can stall for several seconds.
func eventually(_ seconds: Double = 20, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        usleep(10_000)
    }
    return true
}

@Suite struct WebSocketTests {
    let server = TestServer()

    @Test func echoesTextBinaryAndEmptyMessages() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitOpen())
        #expect(socket.status == 101)
        #expect(socket.httpVersion == 11)
        #expect(client.send(socket, "hello"))
        #expect(client.send(socket, Data([0, 1, 2, 255])))
        #expect(client.send(socket, ""))
        #expect(client.send(socket, "привет"))
        #expect(socket.waitMessages(4))
        #expect(socket.messages.map(\.type) == [GAB_WS_TEXT, GAB_WS_BINARY, GAB_WS_TEXT, GAB_WS_TEXT])
        #expect(socket.messages[1].data == Data([0, 1, 2, 255]))
        #expect(socket.texts[0] == "hello" && socket.texts[2] == "" && socket.texts[3] == "привет")
        #expect(client.close(socket))
        #expect(socket.waitClose())
        #expect(socket.error == GAB_OK)
        #expect(socket.code == 1000)
        #expect(socket.events == ["open", "message", "close"])
        #expect(server.lastCloseCode == 1000)
    }

    @Test func httpURLsAreSentAsWebSockets() {
        let client = Client()
        let socket = client.openSocket(server.url("/ws"))
        #expect(socket.waitOpen())
        client.send(socket, "x")
        #expect(socket.waitMessages(1))
    }

    @Test func messagesQueuedBeforeTheHandshakeAreSent() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(client.send(socket, "early"))
        #expect(socket.waitMessages(1))
        #expect(socket.texts == ["early"])
    }

    @Test func oneMebibyteEachWay() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        let big = pattern(1 << 20)
        #expect(client.send(socket, big))
        #expect(client.send(socket, "after"))
        #expect(socket.waitMessages(2))
        #expect(socket.messages.first?.data == big)
        #expect(socket.texts.last == "after")
    }

    @Test func fragmentsAreJoinedIntoOneMessage() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws?fragments"))
        #expect(socket.waitMessages(1))
        #expect(socket.texts == ["Hello, fragmented wörld"])
        #expect(socket.messages.first?.type == GAB_WS_TEXT)
    }

    @Test func closeSendsCodeAndReason() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitOpen())
        #expect(client.close(socket, code: 4001, reason: "done"))
        #expect(!client.close(socket), "a second close is refused")
        #expect(!client.send(socket, "late"), "nothing is sent after close")
        #expect(socket.waitClose())
        #expect(socket.error == GAB_OK)
        #expect(socket.code == 4001)
        #expect(server.lastCloseCode == 4001)
    }

    @Test func closeWaitsAboutTwoSecondsForAServerThatDoesNotAnswer() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws?deaf"))
        #expect(socket.waitOpen())
        let started = Date()
        #expect(client.close(socket, code: 1001, reason: "going away"))
        #expect(socket.waitClose())
        let waited = Date().timeIntervalSince(started)
        #expect(waited >= 1.9 && waited < 10, "\(waited)")   // the deaf server never answers
        #expect(socket.error == GAB_OK)
        #expect(socket.code == 1001)
        #expect(server.lastCloseCode == 1001)
    }

    @Test func closeFinishesWithinTwoSecondsBehindDataTheServerDoesNotRead() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws?noread"))
        #expect(socket.waitOpen())
        #expect(client.send(socket, Data(count: 8 << 20)))
        usleep(200_000)
        let started = Date()
        #expect(client.close(socket))
        #expect(socket.waitClose())
        let waited = Date().timeIntervalSince(started)
        #expect(waited < 10, "\(waited)")   // the server would hold the connection for 30 s
        #expect(socket.error == GAB_OK)
        #expect(socket.code == 1000)
    }

    @Test func messagesQueuedBeforeCloseAreSentFirst() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        for i in 0..<20 { client.send(socket, "m\(i)") }
        client.close(socket)
        #expect(socket.waitClose())
        #expect(socket.texts == (0..<20).map { "m\($0)" })
        #expect(socket.code == 1000)
    }

    @Test func invalidCloseCodesAreRefused() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        for code: Int32 in [999, 1004, 1005, 1006, 1015, 2000, 5000] {
            #expect(!client.close(socket, code: code), "code \(code)")
        }
        #expect(client.close(socket, code: 1001))
        #expect(socket.waitClose())
    }

    @Test func serverCloseIsEchoedAndReported() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws?close=4000"))
        #expect(socket.waitClose())
        #expect(socket.error == GAB_OK)
        #expect(socket.code == 4000)
        #expect(socket.reason == "bye")
        // the client reports the close once its echo is written; the server reads it a moment later
        #expect(eventually { server.lastCloseCode == 4000 }, "the client echoed the CLOSE")
        #expect(socket.events == ["open", "close"])
    }

    @Test(arguments: ["close=999", "close=1004", "close=1005", "close=1006", "close=1015", "close=2000", "close=5000", "close1byte"])
    func invalidCloseFromTheServerIsAProtocolError(option: String) {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws?\(option)"))
        #expect(socket.waitClose())
        #expect(socket.error == GAB_ERR_PROTOCOL)
        #expect(socket.code == 1002)
        #expect(eventually { server.lastCloseCode == 1002 }, "answered with 1002, never echoed")
    }

    @Test(arguments: ["badutf8", "badreason"])
    func textThatIsNotUTF8ClosesWith1007(option: String) {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws?\(option)"))
        #expect(socket.waitClose())
        #expect(socket.error == GAB_ERR_PROTOCOL)
        #expect(socket.code == 1007)
        #expect(socket.messages.isEmpty)
        #expect(eventually { server.lastCloseCode == 1007 })
    }

    @Test func connectionLostWithoutCloseFrameIsAnError() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws?drop"))
        #expect(socket.waitClose())
        #expect(socket.error == GAB_ERR_RECEIVE)
        #expect(socket.code == 1006)
        #expect(!socket.reason.isEmpty)
    }

    @Test func cancelAbortsAtOnce() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitOpen())
        #expect(gab_client_cancel(client.raw, socket.task))
        #expect(socket.waitClose())   // the echo server would keep the socket open
        #expect(socket.error == GAB_ERR_CANCELLED)
        #expect(socket.code == 1006)
        #expect(!client.send(socket, "x"))
        #expect(eventually { server.webSocketsOpen == 0 })
        #expect(server.lastCloseCode == 0, "no close handshake")
    }

    @Test func rejectedHandshakeReportsTheStatus() {
        let client = Client()
        let rejected = client.openSocket(server.wsURL("/ws-reject"))
        #expect(rejected.waitClose())
        #expect(rejected.error == GAB_ERR_HANDSHAKE)
        #expect(rejected.code == 401)
        #expect(rejected.events == ["close"])
        let plain = client.openSocket(server.wsURL("/get"))
        #expect(plain.waitClose())
        #expect(plain.error == GAB_ERR_HANDSHAKE)
        #expect(plain.code == 200)
    }

    @Test func handshakeWithAWrongAcceptKeyOrNoUpgradeFails() {
        let client = Client()
        for option in ["badaccept", "noupgrade"] {
            let socket = client.openSocket(server.wsURL("/ws?\(option)"))
            #expect(socket.waitClose())
            #expect(socket.error == GAB_ERR_HANDSHAKE, "\(option)")
            #expect(socket.code == 101)
            #expect(socket.events == ["close"], "no on_open for \(option)")
            #expect(!socket.reason.isEmpty)
        }
    }

    @Test func invalidArgumentsAreRefused() {
        let client = Client()
        #expect(client.openSocket("ftp://127.0.0.1/ws").task == 0)
        #expect(client.openSocket("not a url").task == 0)
        #expect(client.openSocket(server.wsURL("/ws"), headers: [("X-A", "a\r\nX-Injected: yes")]).task == 0)
        #expect(!gab_ws_send(client.raw, 12345, GAB_WS_TEXT, "x", 1))
        #expect(!gab_ws_close(client.raw, 12345, 1000, nil))
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(!gab_ws_send(client.raw, socket.task, gab_ws_type(rawValue: 7), "x", 1))
    }

    @Test func concurrentSendsFromManyThreads() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for i in 0..<50 { client.send(socket, "\(thread)-\(i)") }
        }
        #expect(socket.waitMessages(400))
        let expected = Set((0..<8).flatMap { t in (0..<50).map { "\(t)-\($0)" } })
        #expect(Set(socket.texts) == expected)
        #expect(socket.texts.count == 400)
    }

    @Test func socketsDoNotUseTheHTTPConnectionLimit() {
        let client = Client { $0.max_connections_per_host = 2 }
        let sockets = (0..<6).map { _ in client.openSocket(server.wsURL("/ws")) }
        for socket in sockets { #expect(socket.waitOpen(3)) }
        let r = client.start(server.url("/get"), timeout: 3)
        #expect(r.wait(5))
        #expect(r.error == GAB_OK && r.text == "GET /get")
        let seventh = client.openSocket(server.wsURL("/ws"))
        #expect(seventh.waitOpen(3))
        client.send(seventh, "7")
        #expect(seventh.waitMessages(1))
    }

    @Test func destroyingTheClientCancelsOpenSockets() {
        var sockets: [SocketRecorder] = []
        do {
            let client = Client()
            for _ in 0..<3 { sockets.append(client.openSocket(server.wsURL("/ws"))) }
            for socket in sockets { #expect(socket.waitOpen()) }
        }
        for socket in sockets {
            #expect(socket.closes == 1)
            #expect(socket.error == GAB_ERR_CANCELLED)
        }
    }

    @Test func handshakeHeadersAreSent() {
        let client = Client(userAgent: "SocketTest/1")
        let socket = client.openSocket(server.wsURL("/ws?headers"), headers: [("Authorization", "Bearer abc"), ("X-App", "1")])
        #expect(socket.waitMessages(1))
        let lines = socket.texts.first ?? ""
        #expect(lines.contains("Authorization: Bearer abc"))
        #expect(lines.contains("X-App: 1"))
        #expect(lines.contains("User-Agent: SocketTest/1"))
        #expect(lines.contains("Upgrade: websocket"))
    }

    @Test func serverPingIsAnsweredWhileIdle() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws?ping"))
        #expect(socket.waitOpen())
        #expect(eventually { server.pongs == 1 })
        #expect(socket.messages.isEmpty, "PINGs are not messages")
    }

    @Test func pingIntervalKeepsAnAnsweringSocketOpen() {
        // each PONG is due one interval after its PING: keep that well above how long a
        // busy CI machine can leave the server's thread waiting (as in pingsGoBetweenFragmentsOfALargeMessage)
        let client = Client(pingInterval: 1)
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitOpen())
        // the second PING goes out only after the first one's PONG arrived
        #expect(eventually { server.pings >= 2 }, "PINGs reach the server")
        #expect(!socket.isClosed)
        client.send(socket, "still here")
        #expect(socket.waitMessages(1))
    }

    /// The server reads 2.5 MiB/s, so the message takes over 3 s to go out. Each PONG
    /// is due 1 s after its PING: in one frame, the PING would wait for the whole message.
    @Test func pingsGoBetweenFragmentsOfALargeMessage() {
        let client = Client(pingInterval: 1)
        let socket = client.openSocket(server.wsURL("/ws?slow"))
        let big = pattern(8 << 20)
        #expect(client.send(socket, big))
        #expect(socket.waitMessages(1, 20))
        #expect(!socket.isClosed, "\(socket.error.map { String(cString: gab_error_name($0)) } ?? "") \(socket.reason)")
        #expect(socket.messages.first?.data == big)
        #expect(server.pings >= 2)
    }

    @Test func missingPongFailsWithTimeout() {
        let client = Client(pingInterval: 0.2)
        let socket = client.openSocket(server.wsURL("/ws?silent"))
        #expect(socket.waitOpen())
        let opened = Date()
        #expect(socket.waitClose())
        #expect(socket.error == GAB_ERR_TIMEOUT)
        #expect(socket.code == 1006)
        #expect(Date().timeIntervalSince(opened) >= 0.3)
    }

    @Test func requestTimeoutCoversOnlyTheHandshake() {
        let client = Client()
        let slow = client.openSocket(server.wsURL("/hang"), timeout: 0.3)
        #expect(slow.waitClose())
        #expect(slow.error == GAB_ERR_TIMEOUT)

        let socket = client.openSocket(server.wsURL("/ws"), timeout: 0.3)
        #expect(socket.waitOpen())
        usleep(600_000)
        #expect(!socket.isClosed)
        client.send(socket, "late")
        #expect(socket.waitMessages(1))
    }

    @Test func tooBigMessageClosesWith1009() {
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(client.send(socket, Data(count: (16 << 20) + 1)))
        #expect(socket.waitClose(20))
        #expect(socket.error == GAB_ERR_PROTOCOL)
        #expect(socket.code == 1009)
        #expect(socket.messages.isEmpty)
        #expect(server.lastCloseCode == 1009)
    }

    @Test func connectionFailureIsReported() {
        let client = Client()
        let socket = client.openSocket("ws://127.0.0.1:1/ws")
        #expect(socket.waitClose())
        #expect(socket.error == GAB_ERR_CONNECT)
        #expect(socket.events == ["close"])
    }
}

@Suite struct SecureWebSocketTests {
    @Test func wssWithCustomCAAndPin() {
        let server = TestServer(tls: true)
        let client = Client(caFile: Resources.path("test-ca.pem"), pin: Resources.pin)
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitOpen())
        client.send(socket, "secure")
        #expect(socket.waitMessages(1))
        #expect(socket.texts == ["secure"])
        client.close(socket)
        #expect(socket.waitClose())
        #expect(socket.error == GAB_OK && socket.code == 1000)
    }

    @Test func wssUsesHTTP1EvenWhenTheServerOffersHTTP2() {
        let server = TestServer(tls: true, http2: true)
        let client = Client(caFile: Resources.path("test-ca.pem"))
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitOpen())
        #expect(socket.httpVersion == 11)
        client.send(socket, "h1")
        #expect(socket.waitMessages(1))
    }

    @Test func untrustedCertificateIsRejected() {
        let server = TestServer(tls: true)
        let client = Client()
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitClose())
        #expect(socket.error == GAB_ERR_TLS)
    }

    @Test func wrongPinIsRejected() {
        let server = TestServer(tls: true)
        let client = Client(caFile: Resources.path("test-ca.pem"), pin: "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        let socket = client.openSocket(server.wsURL("/ws"))
        #expect(socket.waitClose())
        #expect(socket.error == GAB_ERR_TLS)
    }
}
