import CGabriel
import Foundation

// WebSockets: a thin layer over gab_ws_open, gab_ws_send and gab_ws_close.
//
//     let socket = try await api.webSocket("chat")
//     try await socket.send("hello")
//     for try await message in socket.messages { ... }
//     await socket.close()

extension Gabriel {
    /// An open WebSocket connection. Get one from ``Gabriel/webSocket(_:query:headers:)``.
    ///
    /// Send with ``send(_:)-(String)`` and ``send(_:)-(Data)``, read ``messages`` and
    /// finish with ``close()``. Cancelling the task that reads
    /// ``messages``, or releasing the socket, drops the connection at once.
    /// The socket never reconnects: open a new one when it fails.
    public final class WebSocket: Sendable {
        /// One whole message; fragments are joined.
        public enum Message: Sendable, Equatable {
            /// A text message.
            case text(String)
            /// A binary message.
            case data(Data)
        }

        /// The handshake response (status 101) with its headers.
        public let response: Response
        private let client: Gabriel   // keeps the network thread alive
        private let connection: SocketConnection

        init(client: Gabriel, connection: SocketConnection, response: Response) {
            self.client = client
            self.connection = connection
            self.response = response
        }

        deinit { connection.cancel() }

        /// Messages as they arrive. The sequence ends normally after a close
        /// handshake (see ``closeCode``) and throws when the connection fails:
        /// `Gabriel.Error`, or `CancellationError` when cancelled. Messages that
        /// arrive while nobody reads are kept until read. Iterate from one task at
        /// a time; breaking out of the loop leaves the socket open.
        public var messages: AsyncThrowingStream<Message, Swift.Error> {
            AsyncThrowingStream { try await self.connection.receive() }
        }

        /// Queues a text message and returns at once; there is no backpressure and
        /// no limit on the queue. Messages go out in the order queued. Throws when
        /// the socket is closing or closed.
        public func send(_ text: String) async throws {
            var text = text
            try text.withUTF8 { try connection.send(GAB_WS_TEXT, UnsafeRawBufferPointer($0)) }
        }

        /// Queues a binary message and returns at once; there is no backpressure and
        /// no limit on the queue. Messages go out in the order queued. Throws when
        /// the socket is closing or closed.
        public func send(_ data: Data) async throws {
            try data.withUnsafeBytes { try connection.send(GAB_WS_BINARY, $0) }
        }

        /// Closes with code 1000 (normal closure): sends the messages already
        /// queued, then a CLOSE frame, and waits up to 2 seconds for the server's.
        /// Returns once the socket is closed; does nothing more when it already is.
        /// From a cancelled task it drops the connection without a close handshake.
        public func close() async {
            await connection.close(code: 1000, reason: "")
        }

        /// Closes with your own code and reason, like ``close()``. `code` must be one
        /// a client may send: 1000-1003, 1007-1014 or 3000-4999; any other throws
        /// `Gabriel.Error` of kind `.invalidArgument` and leaves the socket open.
        /// `reason` is cut to 123 bytes.
        public func close(code: Int, reason: String = "") async throws {
            let valid = (1000...1003).contains(code) || (1007...1014).contains(code) || (3000...4999).contains(code)
            guard valid else { throw Gabriel.Error(.invalidArgument, "WebSocket close code \(code) is not one a client may send") }
            await connection.close(code: code, reason: reason)
        }

        /// The close code once the socket has closed, nil while it is open. After a
        /// close handshake it is the server's code (1005 if it sent none). After your
        /// own close it is your code when the server closed the connection without
        /// answering. 1002, 1007 or 1009 when the server broke the protocol (bad close
        /// frame, text that is not UTF-8, message over 16 MiB); 1006 when the
        /// connection failed or was cancelled.
        public var closeCode: Int? { connection.closed?.code }

        /// The server's close reason, or the error detail when the connection failed;
        /// nil while the socket is open.
        public var closeReason: String? { connection.closed?.reason }
    }

    /// Opens a WebSocket to `path`, relative to the base URL like the verbs:
    /// `http` and `https` URLs are sent as `ws` and `wss`. The handshake carries
    /// the client's default headers and auth, goes through `onRequest`, and a 401
    /// refreshes a bearer token once. ``Configuration/timeout`` limits only the
    /// handshake; only ``Configuration/webSocketPingInterval`` notices a dead
    /// connection. Sockets do not count toward ``Configuration/maxConnectionsPerHost``. Throws `Gabriel.Error` (kind `.http`) when the server answers
    /// without switching protocols. Goes over the network even when a stub
    /// transport is set.
    public func webSocket(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> WebSocket {
        let original = try makeRequest(.get, path, query: query, body: nil, headers: headers)
        var refreshed = false
        while true {
            var request = original
            let sentToken = try await authorize(&request)
            if let onRequest = configuration.onRequest { try await onRequest(&request) }
            do {
                let socket = try await webSocket(for: request)
                configuration.onResponse?(request, socket.response)
                return socket
            } catch let error as Error where error.kind == .http {
                if let response = error.response { configuration.onResponse?(request, response) }
                guard error.status == 401, !refreshed, case .bearer(let token, let refresh?)? = configuration.auth else { throw error }
                refreshed = true
                if try await token() == sentToken { try await refreshes.run(refresh) }
            }
        }
    }

    /// Low level: opens a WebSocket with the request as is (`ws`, `wss`, `http` or
    /// `https` URL; method and body are ignored, a ``Gabriel/Request/bodyFile`` throws
    /// `.invalidArgument`). No base URL, auth or hooks.
    public func webSocket(for request: Request) async throws -> WebSocket {
        try Task.checkCancellation()
        try validate(request, webSocket: true)
        let connection = SocketConnection(client: try client())
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.start(request, continuation)
            }
        } onCancel: {
            connection.cancel()
        }
        return WebSocket(client: self, connection: connection, response: response)
    }
}

// MARK: - Bridge to the C client

/// State of one WebSocket, shared between its users and the network thread.
final class SocketConnection: @unchecked Sendable {
    private let lock = NSLock()
    private let client: OpaquePointer
    private var task: gab_task = 0
    private var cancelled = false
    private var opening: CheckedContinuation<Gabriel.Response, Swift.Error>?
    private var inbox: [Gabriel.WebSocket.Message] = []
    private var inboxStart = 0
    private var receivers: [CheckedContinuation<Gabriel.WebSocket.Message?, Swift.Error>] = []
    private var closers: [CheckedContinuation<Void, Never>] = []
    private var ending: Result<Void, Swift.Error>?
    private var closeInfo: (code: Int, reason: String)?

    init(client: OpaquePointer) { self.client = client }

    var closed: (code: Int, reason: String)? { lock.withLock { closeInfo } }

    func start(_ request: Gabriel.Request, _ continuation: CheckedContinuation<Gabriel.Response, Swift.Error>) {
        lock.withLock { opening = continuation }
        let context = Unmanaged.passRetained(self).toOpaque()   // released in on_close
        var callbacks = gab_ws_callbacks(context: context, on_open: socketOnOpen, on_message: socketOnMessage,
                                         on_close: socketOnClose)
        let names = request.headers.map { strdup($0.name)! }, values = request.headers.map { strdup($0.value)! }
        defer { (names + values).forEach { free($0) } }
        var headers = zip(names, values).map { gab_header(name: $0, value: $1) }
        let id: gab_task = request.url.absoluteString.withCString { url in
            headers.withUnsafeMutableBufferPointer { h in
                var r = gab_request_make("GET", url)
                r.headers = UnsafePointer(h.baseAddress)
                r.header_count = h.count
                r.timeout = request.timeout
                return gab_ws_open(client, &r, &callbacks)
            }
        }
        if id == 0 {
            Unmanaged<SocketConnection>.fromOpaque(context).release()
            didClose(.failure(Gabriel.Error(.invalidArgument, "invalid WebSocket request")), code: 1006, reason: "")
            return
        }
        let cancelNow = lock.withLock {
            task = id
            return cancelled
        }
        if cancelNow { gab_client_cancel(client, id) }
    }

    func cancel() {
        let id: gab_task = lock.withLock {
            cancelled = true
            return ending == nil ? task : 0
        }
        if id != 0 { gab_client_cancel(client, id) }
    }

    func receive() async throws -> Gabriel.WebSocket.Message? {
        if Task.isCancelled {
            cancel()
            throw CancellationError()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if inboxStart < inbox.count {
                    let message = inbox[inboxStart]
                    inboxStart += 1
                    if inboxStart == inbox.count {
                        inbox.removeAll(keepingCapacity: true)
                        inboxStart = 0
                    }
                    lock.unlock()
                    continuation.resume(returning: message)
                } else if let ending {
                    lock.unlock()
                    continuation.resume(with: ending.map { nil })
                } else {
                    receivers.append(continuation)
                    lock.unlock()
                }
            }
        } onCancel: {
            cancel()
        }
    }

    func send(_ type: gab_ws_type, _ bytes: UnsafeRawBufferPointer) throws {
        let id = lock.withLock { task }
        if gab_ws_send(client, id, type, bytes.baseAddress, bytes.count) { return }
        if case .failure(let error)? = lock.withLock({ ending }) { throw error }
        throw Gabriel.Error(.send, "the WebSocket is closed")
    }

    func close(code: Int, reason: String) async {
        let id = lock.withLock { task }
        _ = reason.withCString { gab_ws_close(client, id, Int32(code), $0) }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if ending != nil {
                    lock.unlock()
                    continuation.resume()
                } else {
                    closers.append(continuation)
                    lock.unlock()
                }
            }
        } onCancel: {
            cancel()
        }
    }

    fileprivate func didOpen(_ response: Gabriel.Response) {
        let pending = lock.withLock {
            defer { opening = nil }
            return opening
        }
        pending?.resume(returning: response)
    }

    fileprivate func didReceive(_ message: Gabriel.WebSocket.Message) {
        let receiver: CheckedContinuation<Gabriel.WebSocket.Message?, Swift.Error>? = lock.withLock {
            if !receivers.isEmpty { return receivers.removeFirst() }
            inbox.append(message)
            return nil
        }
        receiver?.resume(returning: message)
    }

    fileprivate func didClose(_ outcome: Result<Void, Swift.Error>, code: Int, reason: String) {
        let (open, waiting, closing) = lock.withLock {
            ending = outcome
            closeInfo = (code, reason)
            defer {
                opening = nil
                receivers = []
                closers = []
            }
            return (opening, receivers, closers)
        }
        if case .failure(let error) = outcome {
            open?.resume(throwing: error)
        } else {
            open?.resume(throwing: Gabriel.Error(.protocolError, "closed during the handshake"))
        }
        waiting.forEach { $0.resume(with: outcome.map { nil }) }
        closing.forEach { $0.resume() }
    }
}

private func connection(_ context: UnsafeMutableRawPointer?) -> SocketConnection {
    Unmanaged<SocketConnection>.fromOpaque(context!).takeUnretainedValue()
}

private func socketOnOpen(_ context: UnsafeMutableRawPointer?, _ response: UnsafePointer<gab_response>?) {
    connection(context).didOpen(Gabriel.Response(response!.pointee))
}

private func socketOnMessage(_ context: UnsafeMutableRawPointer?, _ type: gab_ws_type, _ data: UnsafeRawPointer?, _ length: Int) {
    let bytes = length == 0 ? Data() : Data(bytes: data!, count: length)
    connection(context).didReceive(type == GAB_WS_BINARY ? .data(bytes) : .text(String(decoding: bytes, as: UTF8.self)))
}

private func socketOnClose(_ context: UnsafeMutableRawPointer?, _ error: gab_error, _ code: Int32, _ reason: UnsafePointer<CChar>?) {
    let c = Unmanaged<SocketConnection>.fromOpaque(context!).takeRetainedValue()
    let text = reason.map { String(cString: $0) } ?? ""
    let outcome: Result<Void, Swift.Error>
    switch error {
    case GAB_OK: outcome = .success(())
    case GAB_ERR_CANCELLED: outcome = .failure(CancellationError())
    case GAB_ERR_HANDSHAKE: outcome = .failure(Gabriel.Error(.http, text, response: Gabriel.Response(status: Int(code))))
    default: outcome = .failure(Gabriel.Error(Gabriel.Error.Kind(error), text))
    }
    c.didClose(outcome, code: Int(code), reason: text)
}
