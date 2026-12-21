import CGabriel
import Foundation
import GabrielNet
import HTTPAPIs
import HTTPTypes
import NetworkTypes
import Synchronization

/// One request on the C client, and the context of its C callbacks from gab_client_start to
/// on_complete. Callbacks arrive on the client's network thread; perform, the reader and the
/// request body's producer run on tasks of their own; `state` is shared by them.
///
/// The response body waits in `State.body` until the reader takes it; past `highWater` bytes
/// the C client pauses the response. The request body goes to the C client one write at a
/// time: each write waits until curl has taken it (on_body_wanted). An on_body_wanted for
/// bytes already written means curl sends the body again (a redirect, or a new connection):
/// the producer is stopped and started again, as a new "generation".
@available(anyAppleOS 27.0, *)
final class Transfer: Sendable {
    static let highWater = 256 << 10
    /// Seconds (31 years); curl takes milliseconds in a long.
    static let longestTimeout = 1e9

    let engine: Engine
    private let state = Mutex(State())

    private struct State {
        var task: gab_task = 0
        var started = false
        var cancelled = false

        // response
        var response: HTTPResponse?
        var headWaiter: CheckedContinuation<HTTPResponse, any Error>?
        var body: [UInt8] = []
        var paused = false
        var trailers: HTTPFields?
        var outcome: Result<Void, any Error>?
        var readWaiter: CheckedContinuation<Void, Never>?
        var doneWaiters: [CheckedContinuation<Void, Never>] = []

        // request body
        var seekable = false
        var knownLength: UInt64?
        var bodyError: (any Error)?          // the producer's, which ends the request
        var generation = 0
        var start: (offset: UInt64, generation: Int)?   // for the producer to begin
        var producing = false                // curl has asked for the body
        var written: UInt64 = 0              // end of the bytes this generation wrote
        var ended = false                    // this generation ended the body
        var taken: UInt64 = 0                // curl has taken the body up to here
        var startWaiter: CheckedContinuation<Void, Never>?
        var writeWaiter: CheckedContinuation<Void, Never>?
        var produced = -1                    // the last generation whose producer returned
        var producerWaiter: CheckedContinuation<Void, Never>?
    }

    /// Thrown to a producer whose request ended or whose body curl wants again.
    struct Stopped: Error {}

    init(_ engine: Engine) { self.engine = engine }

    // MARK: perform

    /// Starts the request. Returns whether its body is written while it runs (send), rather
    /// than none or an empty one.
    func start(_ request: HTTPRequest, url: String, body: HTTPClientRequestBody<GabrielHTTPClient.Writer>?,
               options: GabrielHTTPClient.RequestOptions) throws -> Bool {
        guard let raw = engine.raw else { throw Gabriel.Error(.invalidArgument, "invalid user agent") }
        let (tlsMin, tlsMax) = (Self.tls(options.minimumTLSVersion, else: .v1_2),
                                Self.tls(options.maximumTLSVersion, else: .v1_3))
        let fields = request.headerFields.map { ($0.name.rawName, $0.value) }
        // knownLength 0: an empty body, Content-Length: 0, without running the producer
        let streams = body.map { $0.knownLength != 0 } ?? false
        var length = 0   // body_length: 0 when not known
        if let known = body?.knownLength {
            guard known >= 0, let checked = Int(exactly: known) else {
                throw Gabriel.Error(.invalidArgument, "the request body has a negative knownLength")
            }
            length = checked
        }
        try Self.checkFraming(request.headerFields, length: body == nil ? 0 : body?.knownLength)
        var timeout = 0.0   // no limit
        if let limit = options.timeout {
            guard limit > .zero else { throw Gabriel.Error(.invalidArgument, "the timeout is not positive") }
            let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) / 1e18
            timeout = min(max(seconds, 0.001), Self.longestTimeout)   // below 1 ms, curl would see no limit
        }
        try state.withLock { s in
            if s.cancelled { throw CancellationError() }
            s.seekable = body?.isSeekable ?? false
            s.knownLength = body?.knownLength.map { _ in UInt64(length) }
            // under the lock: callbacks may come before gab_client_start returns, and need the task
            let context = Unmanaged.passRetained(self)
            var callbacks = gab_callbacks(context: context.toOpaque(), on_response: onResponse, on_data: onData,
                                          on_complete: onComplete, on_upload_progress: nil, on_trailers: onTrailers,
                                          on_body_wanted: streams ? onBodyWanted : nil)
            s.task = request.method.rawValue.withCString { method in
                url.withCString { url in
                    withHeaders(fields) { headers, count in
                        var r = gab_request_make(method, url)
                        r.headers = headers
                        r.header_count = count
                        r.max_redirects = UInt32(clamping: max(0, options.maximumRedirects))
                        r.timeout = timeout
                        r.tls_min = tlsMin
                        r.tls_max = tlsMax
                        if streams {
                            r.body_stream = true
                            r.body_length = length
                        } else if body != nil {
                            r.body = UnsafeRawPointer(bitPattern: 1)   // empty, but a body: Content-Length: 0
                        }
                        return gab_client_start(raw, &r, &callbacks)
                    }
                }
            }
            guard s.task != 0 else {
                context.release()
                throw Gabriel.Error(.invalidArgument, "invalid request: a method, header or URL, or the TLS versions")
            }
            s.started = true
            engine.live.add(1, ordering: .relaxed)
        }
        return streams
    }

    /// curl frames the body: it would send a Content-Length of the caller next to its chunks, or
    /// in place of the real length, and the server would read the end of the body wrong.
    private static func checkFraming(_ fields: HTTPFields, length: Int64?) throws {
        guard fields[.transferEncoding] == nil else {
            throw Gabriel.Error(.invalidArgument, "Transfer-Encoding is set by the client, not by the request")
        }
        if let value = fields[.contentLength], value != length.map(String.init) {
            throw Gabriel.Error(.invalidArgument, "Content-Length is not the knownLength of the body")
        }
    }

    private static func tls(_ version: TLSVersion, else standard: TLSVersion) -> gab_tls_version {
        version == standard ? GAB_TLS_DEFAULT : version == .v1_2 ? GAB_TLS_1_2 : GAB_TLS_1_3
    }

    /// Ends the request if it runs; on_complete follows. Before the start, keeps it from starting.
    func cancel() {
        let task: gab_task = state.withLock { s in
            s.cancelled = true
            return s.started && s.outcome == nil ? s.task : 0
        }
        if task != 0, let raw = engine.raw { gab_client_cancel(raw, task) }
    }

    func response() async throws -> HTTPResponse {
        try await withCheckedThrowingContinuation { c in
            state.withLock { s in
                if let response = s.response {
                    c.resume(returning: response)
                } else if case .failure(let error)? = s.outcome {
                    c.resume(throwing: error)
                } else {
                    s.headWaiter = c
                }
            }
        }
    }

    /// Returns once on_complete has run, or at once for a request that never started.
    func completion() async {
        await withCheckedContinuation { c in
            state.withLock { s in
                if !s.started || s.outcome != nil { c.resume() } else { s.doneWaiters.append(c) }
            }
        }
    }

    // MARK: response body

    /// The body bytes received since the last call, waiting for some; `end` with the trailers
    /// once the response is complete. Throws when the request failed, after the last bytes.
    func read() async throws -> (bytes: [UInt8], end: Bool, trailers: HTTPFields?) {
        await withCheckedContinuation { c in
            state.withLock { s in
                if !s.body.isEmpty || s.outcome != nil { c.resume() } else { s.readWaiter = c }
            }
        }
        return try state.withLock { s in
            let bytes = s.body
            s.body = []
            if s.paused, let raw = engine.raw {
                s.paused = false
                gab_client_pause_response(raw, s.task, false)
            }
            switch s.outcome {
            case nil: return (bytes, false, nil)
            case .success: return (bytes, true, s.trailers)
            case .failure(let error):
                guard !bytes.isEmpty else { throw error }
                return (bytes, false, nil)
            }
        }
    }

    // MARK: request body

    /// Runs the body's producer each time curl asks for the body from its start, until the
    /// request ends. A producer whose bytes curl no longer wants is cancelled, as it may wait
    /// for something of its own; the next one starts once it has returned.
    func send(_ body: HTTPClientRequestBody<GabrielHTTPClient.Writer>) async {
        while let (offset, generation) = await nextStart() {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.produce(body, from: offset, generation: generation) }
                await waitForProducer(generation)
                group.cancelAll()
            }
        }
    }

    private func produce(_ body: HTTPClientRequestBody<GabrielHTTPClient.Writer>, from offset: UInt64,
                         generation: Int) async {
        let writer = GabrielHTTPClient.Writer(self, generation: generation, offset: body.isSeekable ? offset : 0)
        do {
            if body.isSeekable {
                try await body.produce(offset: Int64(offset), into: writer)
            } else {
                try await body.produce(into: writer)
            }
            // with all knownLength bytes written the body is whole, finished or not: the request
            // may have succeeded already
            if !state.withLock({ $0.ended || $0.generation != generation || $0.written == $0.knownLength }) {
                fail(Gabriel.Error(.invalidArgument, "the request body was not finished"), generation)
            }
        } catch is Stopped {
            // ours: the request ended, or curl wants the body again
        } catch {
            fail(error, generation)
        }
        state.withLock { s in
            s.produced = generation
            s.producerWaiter.take()?.resume()
        }
    }

    /// Returns once the producer of `generation` has returned, or is no longer wanted: curl
    /// wants the body again, or the request ended.
    private func waitForProducer(_ generation: Int) async {
        await withCheckedContinuation { c in
            state.withLock { s in
                if s.produced == generation || s.generation != generation || s.outcome != nil {
                    c.resume()
                } else {
                    s.producerWaiter = c
                }
            }
        }
    }

    /// The next start of the producer, nil once the request ended. Internal for the tests.
    func nextStart() async -> (offset: UInt64, generation: Int)? {
        while true {
            await withCheckedContinuation { c in
                state.withLock { s in
                    if s.start != nil || s.outcome != nil { c.resume() } else { s.startWaiter = c }
                }
            }
            let next: (offset: UInt64, generation: Int)?? = state.withLock { s in
                if s.outcome != nil { return .some(nil) }
                defer { s.start = nil }
                return s.start.map { .some($0) }
            }
            if let next { return next }
        }
    }

    /// Ends the request with the producer's error, unless curl wants the body again or the
    /// request ended already.
    private func fail(_ error: any Error, _ generation: Int) {
        let failed = state.withLock { s in
            guard s.generation == generation, s.outcome == nil else { return false }
            s.bodyError = error
            return true
        }
        if failed { cancel() }
    }

    /// Hands bytes to the C client at `offset`, then waits until curl has taken them.
    ///
    /// The C client refuses a write when the request has ended, and when curl wants the body
    /// again: it drops what was written on the network thread (a 307, a new connection), and a
    /// write past that is refused before the on_body_wanted that tells this generation. So a
    /// refusal is no error of the producer: the write waits for that call or for the outcome,
    /// and throws Stopped. What the producer did wrong is checked here, before the C client.
    func write(_ bytes: [UInt8], at offset: UInt64, generation: Int) async throws {
        let end = offset + UInt64(bytes.count)
        let task = try state.withLock { s in
            guard s.generation == generation, s.outcome == nil else { throw Stopped() }
            guard !s.ended else { throw Gabriel.Error(.invalidArgument, "the request body was written after its end") }
            if let known = s.knownLength, end > known {
                throw Gabriel.Error(.invalidArgument, "the request body is longer than its knownLength")
            }
            s.written = end
            return s.task
        }
        let accepted = bytes.withUnsafeBytes { gab_client_write_body(engine.raw, task, offset, $0.baseAddress, $0.count) }
        await waitForCurl { s in s.generation != generation || s.outcome != nil || (accepted && s.taken >= end) }
        try state.withLock { s in
            guard s.generation == generation, s.outcome == nil else { throw Stopped() }
        }
    }

    /// Checks an end of the body at `offset` with `trailers`. For the writer to call before it
    /// writes the last bytes: once curl has all of knownLength, the request can succeed before
    /// a mistake is found.
    func checkEnd(at offset: UInt64, trailers: HTTPFields?, generation: Int) throws {
        try state.withLock { s in
            guard s.generation == generation, s.outcome == nil else { throw Stopped() }
            if let known = s.knownLength {
                guard offset >= known else { throw Gabriel.Error(.invalidArgument, "the request body is shorter than its knownLength") }
                guard offset == known else { throw Gabriel.Error(.invalidArgument, "the request body is longer than its knownLength") }
                guard trailers?.isEmpty ?? true else { throw Gabriel.Error(.invalidArgument, "trailers need a request body without knownLength") }
            }
            // as the C client checks them (gab_client_start): no control character but HTAB
            guard trailers?.allSatisfy({ $0.value.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F || $0 == 0x09 } }) ?? true else {
                throw Gabriel.Error(.invalidArgument, "a trailer value holds a control character")
            }
        }
    }

    /// Ends the body at `offset`, with trailers, both checked with checkEnd. A refusal of the C
    /// client is handled as in write.
    func end(at offset: UInt64, trailers: HTTPFields?, generation: Int) async throws {
        let fields = trailers.map { $0.map { ($0.name.rawName, $0.value) } } ?? []
        let task = try state.withLock { s in
            guard s.generation == generation, s.outcome == nil else { throw Stopped() }
            s.ended = true   // before gab_client_end_body: curl may want the body again at once
            return s.task
        }
        guard !withHeaders(fields, { gab_client_end_body(engine.raw, task, offset, $0, $1) }) else { return }
        await waitForCurl { s in s.generation != generation || s.outcome != nil }
        throw Stopped()
    }

    /// Waits until `ready`, checked on each on_body_wanted and on the outcome.
    private func waitForCurl(_ ready: @escaping (borrowing State) -> Bool) async {
        while true {
            await withCheckedContinuation { c in
                state.withLock { s in
                    if ready(s) { c.resume() } else { s.writeWaiter = c }
                }
            }
            if state.withLock({ ready($0) }) { return }
        }
    }

    // MARK: C callbacks

    fileprivate func received(_ response: HTTPResponse) {
        state.withLock { s in
            s.response = response
            s.headWaiter.take()?.resume(returning: response)
        }
    }

    fileprivate func received(_ data: UnsafeRawBufferPointer) {
        state.withLock { s in
            s.body.append(contentsOf: data)
            if s.body.count >= Self.highWater, !s.paused, let raw = engine.raw {
                s.paused = true   // under the lock, so that the reader's resume cannot come first
                gab_client_pause_response(raw, s.task, true)
            }
            s.readWaiter.take()?.resume()
        }
    }

    fileprivate func received(trailers: HTTPFields) {
        state.withLock { $0.trailers = trailers }
    }

    /// on_body_wanted. Internal for the tests.
    func wanted(_ offset: UInt64) {
        state.withLock { s in
            if !s.producing {
                s.producing = true
                s.start = (offset, s.generation)
            } else if s.ended || offset < s.written {   // the body again
                s.generation += 1
                s.start = (offset, s.generation)
                s.written = s.seekable ? offset : 0
                s.ended = false
                s.producerWaiter.take()?.resume()
            }
            s.taken = offset
            s.startWaiter.take()?.resume()
            s.writeWaiter.take()?.resume()
        }
    }

    fileprivate func completed(_ error: gab_error, _ message: String) {
        let waiters = state.withLock { s in
            let failure: (any Error)? = switch error {
            case GAB_OK: nil
            case GAB_ERR_CANCELLED: s.bodyError ?? CancellationError()
            default: s.bodyError ?? Gabriel.Error(Self.kind(error), message)
            }
            s.outcome = failure.map { .failure($0) } ?? .success(())
            if let failure { s.headWaiter.take()?.resume(throwing: failure) }
            s.readWaiter.take()?.resume()
            s.startWaiter.take()?.resume()
            s.producerWaiter.take()?.resume()
            s.writeWaiter.take()?.resume()
            defer { s.doneWaiters = [] }
            return s.doneWaiters
        }
        engine.live.subtract(1, ordering: .relaxed)
        waiters.forEach { $0.resume() }
    }

    private static func kind(_ error: gab_error) -> Gabriel.Error.Kind {
        switch error {
        case GAB_ERR_INVALID_ARGUMENT: .invalidArgument
        case GAB_ERR_TIMEOUT: .timeout
        case GAB_ERR_RESOLVE: .resolve
        case GAB_ERR_CONNECT: .connect
        case GAB_ERR_TLS: .tls
        case GAB_ERR_TOO_MANY_REDIRECTS: .tooManyRedirects
        case GAB_ERR_SEND: .send
        case GAB_ERR_RECEIVE: .receive
        case GAB_ERR_PROTOCOL: .protocolError
        default: .internal
        }
    }
}

/// Calls `body` with the fields as C headers.
private func withHeaders<R>(_ fields: [(String, String)], _ body: (UnsafePointer<gab_header>?, Int) -> R) -> R {
    let names = fields.map { strdup($0.0)! }, values = fields.map { strdup($0.1)! }
    defer { (names + values).forEach { free($0) } }
    let headers = zip(names, values).map { gab_header(name: $0, value: $1) }
    return headers.withUnsafeBufferPointer { body($0.baseAddress, $0.count) }
}

@available(anyAppleOS 27.0, *)
private func transfer(_ context: UnsafeMutableRawPointer?) -> Transfer {
    Unmanaged<Transfer>.fromOpaque(context!).takeUnretainedValue()
}

@available(anyAppleOS 27.0, *)
private func fields(_ headers: UnsafePointer<gab_header>?, _ count: Int) -> HTTPFields {
    var fields = HTTPFields()
    for i in 0..<count {
        guard let name = HTTPField.Name(String(cString: headers![i].name)) else { continue }
        fields.append(HTTPField(name: name, value: String(cString: headers![i].value)))
    }
    return fields
}

@available(anyAppleOS 27.0, *)
private func onResponse(_ context: UnsafeMutableRawPointer?, _ response: UnsafePointer<gab_response>?) {
    let r = response!.pointee
    transfer(context).received(HTTPResponse(status: .init(code: Int(r.status)),
                                            headerFields: fields(r.headers, r.header_count)))
}

@available(anyAppleOS 27.0, *)
private func onData(_ context: UnsafeMutableRawPointer?, _ data: UnsafeRawPointer?, _ length: Int) {
    transfer(context).received(UnsafeRawBufferPointer(start: data, count: length))
}

@available(anyAppleOS 27.0, *)
private func onTrailers(_ context: UnsafeMutableRawPointer?, _ trailers: UnsafePointer<gab_header>?, _ count: Int) {
    transfer(context).received(trailers: fields(trailers, count))
}

@available(anyAppleOS 27.0, *)
private func onBodyWanted(_ context: UnsafeMutableRawPointer?, _ task: gab_task, _ offset: UInt64) {
    transfer(context).wanted(offset)   // the task is set before: start holds the lock around gab_client_start
}

@available(anyAppleOS 27.0, *)
private func onComplete(_ context: UnsafeMutableRawPointer?, _ error: gab_error, _ message: UnsafePointer<CChar>?,
                        _ metrics: UnsafePointer<gab_metrics>?) {
    let t = Unmanaged<Transfer>.fromOpaque(context!).takeRetainedValue()
    t.completed(error, message.map { String(cString: $0) } ?? "")
}
