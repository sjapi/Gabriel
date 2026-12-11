import Foundation

// Server-sent events (text/event-stream, WHATWG HTML 9.2) over a streamed GET.
//
//     for try await event in try await api.events("live/scores") {
//         print(event.type, event.data)
//     }

extension Gabriel {
    /// One server-sent event from a `text/event-stream` response.
    public struct ServerSentEvent: Sendable, Equatable {
        /// The `event:` field; "message" when the server named none.
        public var type: String
        /// The `data:` lines joined with "\n".
        public var data: String
        /// The last event ID when this event arrived, or nil: an `id:` field carries over
        /// to the events after it until another one replaces it (an empty `id:` clears it).
        /// Before the first `id:`, the `Last-Event-ID` header the stream was opened with.
        public var id: String?

        /// Creates an event, for example to compare with in tests.
        public init(type: String = "message", data: String, id: String? = nil) {
            self.type = type
            self.data = data
            self.id = id
        }
    }

    /// The events of a `text/event-stream` response, from
    /// ``Gabriel/events(_:query:headers:)``: iterate it once with `for try await`.
    /// Only the first iteration gets events; a second one ends at once. Leaving the
    /// first loop cancels the request, also while you keep the stream.
    /// It also keeps what you need to open the stream again: ``lastEventID`` and
    /// ``retry`` follow the events the loop has reached, so read them after the loop
    /// ends or throws.
    public struct EventStream: AsyncSequence, Sendable {
        /// An event.
        public typealias Element = ServerSentEvent

        let items: AsyncThrowingStream<EventItem, Swift.Error>
        let state: EventState
        let reader: Task<Void, Never>

        /// The ID to send as `Last-Event-ID` when you open the stream again, or nil.
        /// It is the last `id:` field the loop has reached, also one in a block without
        /// data, which brings no event; at first, the `Last-Event-ID` header this
        /// stream was opened with. An empty `id:` clears it.
        public var lastEventID: String? { state.get().lastEventID }

        /// How long to wait before opening the stream again, when the server set it
        /// with a `retry:` field the loop has reached, also one without an event; nil
        /// when it did not.
        public var retry: Duration? { state.get().retry }

        /// Creates the iterator. The first one gives the events and cancels the request
        /// when it is dropped, as when its loop ends; any other ends at once.
        public func makeAsyncIterator() -> Iterator {
            guard state.claim() else { return Iterator(items: nil, state: state, owner: nil) }
            return Iterator(items: items.makeAsyncIterator(), state: state, owner: ReaderOwner(reader))
        }

        /// Gives the events in order and updates ``EventStream/lastEventID`` and
        /// ``EventStream/retry`` as it goes.
        public struct Iterator: AsyncIteratorProtocol {
            var items: AsyncThrowingStream<EventItem, Swift.Error>.Iterator?
            let state: EventState
            /// Cancels the request once the last copy of this iterator is gone.
            let owner: ReaderOwner?

            /// The next event; nil when the server has closed the stream, and at once
            /// for an iterator other than the stream's first.
            public mutating func next() async throws -> ServerSentEvent? {
                guard items != nil else { return nil }
                while let item = try await items!.next() {
                    state.set(lastEventID: item.lastEventID, retry: item.retry)
                    if let event = item.event { return event }
                }
                return nil
            }
        }
    }

    /// Opens a stream of server-sent events at `path`, relative to the base URL like
    /// the verbs. Returns once the response head arrives; events follow as they come.
    /// The request carries the client's default headers and auth, goes through
    /// `onRequest`, and a 401 refreshes a bearer token once. It asks for
    /// `text/event-stream` (only `headers` can name another `Accept`) and is not
    /// retried. Throws `Gabriel.Error` (kind `.http`) for an error status, with at most
    /// the first 64 KiB of its body, read for at most ``Configuration/timeout`` (10
    /// seconds when that is 0); `.protocolError` when the response is not
    /// `text/event-stream`.
    ///
    /// The stream has no timeout: only ``Configuration/connectTimeout`` applies. A
    /// connection that goes quiet without closing, because the server hangs or the
    /// network drops without notice, keeps the loop waiting (TCP keep-alive notices a
    /// lost peer only after minutes, if at all). To give up sooner, cancel the task
    /// that runs the loop, for example when no event has come for longer than the
    /// server's usual quiet time. Comments, which servers often send as a heartbeat,
    /// are not events and are not delivered.
    ///
    /// The sequence ends when the server closes the stream; an event cut off by the
    /// end is dropped. An event or line larger than 1 MiB ends it with
    /// `.protocolError`, after the events before it. Leaving the loop, or cancelling its
    /// task, cancels the request, also while you keep the stream; it can be iterated
    /// only once. Events that arrive while the loop is busy are kept in memory until it
    /// reaches them, without limit, as for ``stream(for:)``: a loop that is slower
    /// than the server for a long time makes them pile up. There is no automatic reconnect: open the stream
    /// again with ``EventStream/lastEventID`` as the `Last-Event-ID` header, after
    /// ``EventStream/retry``. A stub ``Configuration/transport`` is used like the
    /// network: its response's whole body is read as the stream.
    public func events(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> EventStream {
        var original = try makeRequest(.get, path, query: query, body: nil, headers: headers)
        original.timeout = 0
        // the client's default Accept (often application/json) would ask for something else
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare("Accept") == .orderedSame }) {
            original.setValue("text/event-stream", forHeader: "Accept")
        }
        if original.value(forHeader: "Cache-Control") == nil { original.setValue("no-cache", forHeader: "Cache-Control") }

        var refreshed = false
        while true {
            var request = original
            let sentToken = try await authorize(&request)
            if let onRequest = configuration.onRequest { try await onRequest(&request) }
            var (response, body) = try await openEventStream(request)
            configuration.onResponse?(request, response)
            if response.status == 401, !refreshed, case .bearer(let token, let refresh?)? = configuration.auth {
                refreshed = true
                if try await token() == sentToken { try await refreshes.run(refresh) }
                continue
            }
            guard response.isSuccess else {
                response.body = await errorBody(body, within: Self.errorBodyTime(configuration.timeout))
                try Task.checkCancellation()
                throw Error(.http, response: response)
            }
            let type = response.value(forHeader: "Content-Type") ?? ""
            guard type.lowercased().hasPrefix("text/event-stream") else {
                throw Error(.protocolError, "expected text/event-stream, got \(type.isEmpty ? "no Content-Type" : type)")
            }
            let sentID = request.value(forHeader: "Last-Event-ID").flatMap { $0.isEmpty ? nil : $0 }
            let (items, continuation) = AsyncThrowingStream<EventItem, Swift.Error>.makeStream()
            let reader = Task {
                var parser = EventParser(lastEventID: sentID)
                do {
                    for try await chunk in body { try parser.feed(chunk) { continuation.yield($0) } }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // when no loop ever runs, or its task is cancelled; leaving a loop is handled by
            // the iterator, since a stream that is still held does not terminate
            continuation.onTermination = { _ in reader.cancel() }
            return EventStream(items: items, state: EventState(lastEventID: sentID), reader: reader)
        }
    }

    /// The response head and its body: from the network, or the stub transport's
    /// whole body as one piece.
    private func openEventStream(_ request: Request) async throws -> (Response, AsyncThrowingStream<Data, Swift.Error>) {
        try validate(request)   // also for a stub, so tests catch what the network refuses
        guard let stub = configuration.transport else { return try await stream(for: request) }
        var response = try await stub(request)
        let body = response.body
        response.body = Data()
        return (response, AsyncThrowingStream { $0.yield(body); $0.finish() })
    }

    /// How long an error body is read: the client's timeout, or 10 seconds without one
    /// (the stream itself has none, and an error body that never ends would hang the caller).
    static func errorBodyTime(_ timeout: TimeInterval) -> Duration { timeout > 0 ? .seconds(timeout) : .seconds(10) }

    /// Reads at most 64 KiB of an error body, for at most `limit`.
    func errorBody(_ body: AsyncThrowingStream<Data, Swift.Error>, within limit: Duration) async -> Data {
        let collected = Collected()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                // leaving the loop, or cancelling it, cancels the transfer
                do {
                    for try await chunk in body {
                        if collected.append(chunk, limit: 64 << 10) { break }
                    }
                } catch {}   // keep what arrived
            }
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
        return collected.data
    }
}

/// One step of an event stream: an event, or a change of the last event ID or the
/// reconnection time; each carries both as they are after it.
struct EventItem: Sendable {
    var event: Gabriel.ServerSentEvent?
    var lastEventID: String?
    var retry: Duration?
}

/// What an ``Gabriel/EventStream`` has reached, shared by it and its iterator.
final class EventState: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEventID: String?
    private var retry: Duration?
    private var claimed = false

    init(lastEventID: String?) { self.lastEventID = lastEventID }

    /// True the first time only: the stream's first iterator gets the events.
    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }

    func get() -> (lastEventID: String?, retry: Duration?) { lock.withLock { (lastEventID, retry) } }

    func set(lastEventID: String?, retry: Duration?) {
        lock.withLock {
            self.lastEventID = lastEventID
            self.retry = retry
        }
    }
}

/// Cancels the task that reads an event stream when the iterator that owns it is gone,
/// as when its `for` loop ends.
final class ReaderOwner: Sendable {
    let reader: Task<Void, Never>

    init(_ reader: Task<Void, Never>) { self.reader = reader }

    deinit { reader.cancel() }
}

/// Bytes gathered by one task and read by another.
private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()

    var data: Data { lock.withLock { bytes } }

    /// Appends up to `limit` bytes in all; returns whether the limit is reached.
    func append(_ chunk: Data, limit: Int) -> Bool {
        lock.withLock {
            bytes.append(chunk.prefix(limit - bytes.count))
            return bytes.count >= limit
        }
    }
}

/// Turns `text/event-stream` bytes into events, piece by piece: lines may end in
/// CRLF, LF or CR, and a piece may end anywhere, even between CR and LF. Lines are
/// split into field and value on bytes, as WHATWG HTML 9.2.6 does on code points:
/// a colon or space followed by a combining mark still counts.
struct EventParser {
    /// The most bytes a line, or the data of one event, may take.
    static let limit = 1 << 20

    private var line: [UInt8] = []
    private var afterCR = false
    private var started = false
    private var type: [UInt8] = []
    private var data: [UInt8] = []
    private var hasData = false
    /// The last event ID buffer: `id:` lines set it, the end of a block commits it.
    private var idBuffer: [UInt8]
    /// The last event ID, as of the last block.
    private(set) var lastEventID: String?
    /// The reconnection time; a `retry:` line sets it at once.
    private(set) var retry: Duration?

    /// `lastEventID`: the `Last-Event-ID` the stream was opened with.
    init(lastEventID: String? = nil) {
        self.lastEventID = lastEventID
        idBuffer = Array((lastEventID ?? "").utf8)
    }

    /// Hands each event, and each change of ``lastEventID`` or ``retry`` without one,
    /// to `emit` as soon as it is parsed. Throws `.protocolError` when a line or an
    /// event's data grows past ``limit``, after handing over everything before it.
    mutating func feed(_ bytes: Data, _ emit: (EventItem) -> Void) throws {
        for byte in bytes {
            if afterCR {
                afterCR = false
                if byte == 0x0A { continue }   // the LF of a CRLF
            }
            switch byte {
            case 0x0D:
                afterCR = true
                fallthrough
            case 0x0A:
                try take(line[...], emit)
                line.removeAll(keepingCapacity: true)
            default:
                guard line.count < Self.limit else { throw tooLarge }
                line.append(byte)
            }
        }
    }

    private var tooLarge: Gabriel.Error { Gabriel.Error(.protocolError, "server-sent event larger than 1 MiB") }

    private func item(_ event: Gabriel.ServerSentEvent? = nil) -> EventItem {
        EventItem(event: event, lastEventID: lastEventID, retry: retry)
    }

    /// Handles one line; a blank one ends the block.
    private mutating func take(_ line: ArraySlice<UInt8>, _ emit: (EventItem) -> Void) throws {
        var text = line
        if !started {
            started = true
            if text.starts(with: [0xEF, 0xBB, 0xBF]) { text = text.dropFirst(3) }   // a byte order mark
        }
        if text.isEmpty { return dispatch(emit) }
        if text.first == 0x3A { return }   // ":" starts a comment
        let field: ArraySlice<UInt8>, value: ArraySlice<UInt8>
        if let colon = text.firstIndex(of: 0x3A) {
            field = text[..<colon]
            let rest = text[(colon + 1)...]
            value = rest.first == 0x20 ? rest.dropFirst() : rest
        } else {
            field = text
            value = []
        }
        if field.elementsEqual("event".utf8) {
            type = Array(value)
        } else if field.elementsEqual("data".utf8) {
            guard data.count + value.count < Self.limit else { throw tooLarge }
            data += value
            data.append(0x0A)
            hasData = true
        } else if field.elementsEqual("id".utf8), !value.contains(0) {
            idBuffer = Array(value)
        } else if field.elementsEqual("retry".utf8), !value.isEmpty, value.allSatisfy({ (0x30...0x39).contains($0) }),
                  let ms = Int(String(decoding: value, as: UTF8.self)) {
            // the reconnection time belongs to the stream, not to an event: it holds at once
            retry = .milliseconds(ms)
            emit(item())
        }
    }

    /// Ends a block: commits the last event ID, then hands over the event, if it has data,
    /// or else a changed ID alone.
    private mutating func dispatch(_ emit: (EventItem) -> Void) {
        let id = idBuffer.isEmpty ? nil : String(decoding: idBuffer, as: UTF8.self)
        let idChanged = id != lastEventID
        lastEventID = id
        defer {
            type = []
            data = []
            hasData = false
        }
        if hasData {
            emit(item(Gabriel.ServerSentEvent(type: type.isEmpty ? "message" : String(decoding: type, as: UTF8.self),
                                              data: String(decoding: data.dropLast(), as: UTF8.self), id: id)))
        } else if idChanged {
            emit(item())
        }
    }
}
