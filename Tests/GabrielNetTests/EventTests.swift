@testable import GabrielNet
import GabrielTestSupport
import Foundation
import Testing

extension Server {
    /// /endless responses the server is still sending.
    var endlessOpen: Int32 { ts_server_endless_open(raw) }
}

@Suite struct EventTests {
    let server = Server()

    /// What /sse sends, cut into chunks at awkward places (test_server.c).
    let expected = [
        Gabriel.ServerSentEvent(type: "greet", data: "hello", id: "1"),
        Gabriel.ServerSentEvent(data: "line one\nline two", id: "1"),
        Gabriel.ServerSentEvent(data: "no space", id: "1"),
        Gabriel.ServerSentEvent(data: "cr only", id: "1"),
        Gabriel.ServerSentEvent(data: ""),
    ]

    @Test func eventsArriveParsed() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        var events: [Gabriel.ServerSentEvent] = []
        let stream = try await api.events("sse")
        for try await event in stream { events.append(event) }
        #expect(events == expected)
        #expect(stream.lastEventID == nil)   // the last block cleared it
        #expect(stream.retry == .milliseconds(2500))
    }

    /// The stream of a stub transport that sends `body`.
    func events(_ body: String, headers: [String: String] = [:]) async throws -> Gabriel.EventStream {
        let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
            $0.transport = { _ in Gabriel.Response(headers: ["Content-Type": "text/event-stream"], body: Data(body.utf8)) }
        }
        return try await api.events("live", headers: headers)
    }

    @Test func retryAndIDWithoutDataAreKeptForTheStream() async throws {
        // neither block has data, so neither is an event, but both set what a reconnect uses
        let stream = try await events("id: 1\ndata: a\n\nretry: 5000\n\nid: 9\n\n")
        var seen: [(Gabriel.ServerSentEvent, String?, Duration?)] = []
        for try await event in stream { seen.append((event, stream.lastEventID, stream.retry)) }
        #expect(seen.count == 1)
        #expect(seen.first?.0 == .init(data: "a", id: "1"))
        #expect(seen.first?.1 == "1")   // only what the loop has reached
        #expect(seen.first?.2 == nil)
        #expect(stream.lastEventID == "9")
        #expect(stream.retry == .milliseconds(5000))
    }

    @Test func retryCarriesOverAndHoldsWithoutABlankLine() async throws {
        let stream = try await events("retry: 100\ndata: a\n\ndata: b\n\nretry: 200\nretry: 300")   // the last line has no end: dropped
        var retries: [Duration?] = []
        for try await _ in stream { retries.append(stream.retry) }
        #expect(retries == [.milliseconds(100), .milliseconds(100)])
        #expect(stream.retry == .milliseconds(200))
    }

    @Test func lastEventIDStartsAsTheHeaderSent() async throws {
        let stream = try await events("data: a\n\nid: 6\ndata: b\n\n", headers: ["Last-Event-ID": "5"])
        #expect(stream.lastEventID == "5")
        var events: [Gabriel.ServerSentEvent] = []
        for try await event in stream { events.append(event) }
        #expect(events == [.init(data: "a", id: "5"), .init(data: "b", id: "6")])
        #expect(stream.lastEventID == "6")
    }

    @Test func idWithNULIsIgnored() async throws {
        let stream = try await events("id: 1\ndata: a\n\nid: 2\0x\ndata: b\n\nid: 3\0\n\n")
        var events: [Gabriel.ServerSentEvent] = []
        for try await event in stream { events.append(event) }
        #expect(events == [.init(data: "a", id: "1"), .init(data: "b", id: "1")])
        #expect(stream.lastEventID == "1")
    }

    @Test func retryThatIsNotOnlyDigitsIsIgnored() async throws {
        let stream = try await events("retry: 1000\nretry: 12a\nretry: -5\nretry: 1 000\nretry: 99999999999999999999999\nretry:\nretry\ndata: a\n\n")
        for try await _ in stream {}
        #expect(stream.retry == .milliseconds(1000))
    }

    @Test func byteOrderMarkSplitAcrossPiecesIsSkipped() throws {
        for cut in 1...3 {
            let bytes = Data([0xEF, 0xBB, 0xBF] + Array("data: a\n\n".utf8))
            var parser = EventParser()
            var items: [EventItem] = []
            try parser.feed(bytes.prefix(cut)) { items.append($0) }
            try parser.feed(bytes.dropFirst(cut)) { items.append($0) }
            #expect(items.map(\.event) == [.init(data: "a")], "cut at \(cut)")
        }
        // only at the very start: a second one is part of the field name
        var parser = EventParser()
        var items: [EventItem] = []
        try parser.feed(Data([0xEF, 0xBB, 0xBF, 0xEF, 0xBB, 0xBF] + Array("data: a\n\n".utf8))) { items.append($0) }
        #expect(items.isEmpty)
    }

    @Test func crlfSplitAcrossPiecesIsOneLineEnd() throws {
        // a CR ends the line at once; the LF in the next piece must not end another one
        let bytes = Data("data: a\r\n\r\ndata: b\r\n\r\n".utf8)
        for cut in 1..<bytes.count {
            var parser = EventParser()
            var items: [EventItem] = []
            try parser.feed(bytes.prefix(cut)) { items.append($0) }
            try parser.feed(bytes.dropFirst(cut)) { items.append($0) }
            #expect(items.map(\.event) == [.init(data: "a"), .init(data: "b")], "cut at \(cut)")
        }
        // CR, LF in two pieces between data lines: one line end, so both lines are in one event
        var parser = EventParser()
        var items: [EventItem] = []
        for piece in ["data: a\r", "\ndata: b\r", "\n\r", "\n"] { try parser.feed(Data(piece.utf8)) { items.append($0) } }
        #expect(items.map(\.event) == [.init(data: "a\nb")])
    }

    @Test func requestAsksForAnEventStream() async throws {
        let seen = Recorder()
        let api = Gabriel(baseURL: server.url("/")) { $0.onResponse = { request, _ in seen.add(request) } }
        for try await _ in try await api.events("sse") {}
        #expect(seen.requests.first?.value(forHeader: "Accept") == "text/event-stream")
        #expect(seen.requests.first?.timeout == 0)
    }

    @Test func clientAcceptHeaderIsNotSent() async throws {
        let seen = Recorder()
        let api = Gabriel(baseURL: server.url("/")) {
            $0.headers = ["Accept": "application/json"]
            $0.onResponse = { request, _ in seen.add(request) }
        }
        for try await _ in try await api.events("sse") {}
        #expect(seen.requests.last?.value(forHeader: "Accept") == "text/event-stream")
        for try await _ in try await api.events("sse", headers: ["accept": "text/event-stream; q=1"]) {}
        #expect(seen.requests.last?.value(forHeader: "Accept") == "text/event-stream; q=1")
    }

    @Test func errorStatusThrows() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        await #expect { _ = try await api.events("status/503") } throws: { ($0 as? Gabriel.Error)?.status == 503 }
    }

    @Test func otherContentTypesAreRefused() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        await #expect { _ = try await api.events("get") } throws: { ($0 as? Gabriel.Error)?.kind == .protocolError }
    }

    @Test func leavingTheLoopCancelsTheRequest() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        for try await event in try await api.events("endless/200/10") {
            #expect(event.data == "tick 0")
            #expect(server.endlessOpen == 1)
            break
        }
        // the server stops sending once the client has closed the connection
        #expect(await eventually { server.endlessOpen == 0 })
    }

    @Test func leavingTheLoopCancelsTheRequestWhileTheStreamIsKept() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let stream = try await api.events("endless/200/10")
        for try await event in stream {
            #expect(event.data == "tick 0")
            break
        }
        // the stream is still held, to read lastEventID and retry after the loop
        let closed = await eventually(10) { server.endlessOpen == 0 }
        #expect(closed)
        guard closed else { return }   // a second loop would wait for an endless stream
        #expect(stream.lastEventID == nil)
        // a stream is iterated once: a second loop ends at once
        var again = 0
        for try await _ in stream { again += 1 }
        #expect(again == 0)
    }

    @Test func endlessErrorBodyIsCutAt64KiB() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        await #expect { _ = try await api.events("endless/503/1") } throws: {
            ($0 as? Gabriel.Error)?.status == 503 && ($0 as? Gabriel.Error)?.response?.body.count == 64 << 10
        }
        #expect(await eventually { server.endlessOpen == 0 })
    }

    @Test func slowErrorBodyIsReadForTheClientTimeout() async throws {
        // 1 KiB every 500 ms: 64 KiB would take 32 s, so only the 1 s timeout can end the read
        let api = Gabriel(baseURL: server.url("/")) { $0.timeout = 1 }
        let started = Date()
        await #expect { _ = try await api.events("endless/503/500") } throws: {
            ($0 as? Gabriel.Error)?.status == 503 && ($0 as? Gabriel.Error)?.response?.body.count ?? 0 < 64 << 10
        }
        #expect(Date().timeIntervalSince(started) < 25)
        #expect(await eventually { server.endlessOpen == 0 })
    }

    @Test func errorBodyLimitIsTheTimeoutOrTenSecondsAndKeepsWhatArrived() async throws {
        #expect(Gabriel.errorBodyTime(0) == .seconds(10))
        #expect(Gabriel.errorBodyTime(2.5) == .seconds(2.5))
        // a body that never ends is cut at the limit, keeping what arrived
        let (body, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        continuation.yield(Data("x".utf8))
        let started = Date()
        let data = await Gabriel().errorBody(body, within: .seconds(1))
        #expect(data == Data("x".utf8))
        #expect(Date().timeIntervalSince(started) < 25)
        continuation.finish()
    }

    @Test(arguments: [false, true])
    func eventsLargerThanOneMebibyteEndTheStream(manyLines: Bool) async throws {
        let body = manyLines ? String(repeating: "data: \(String(repeating: "x", count: 1000))\n", count: 1100)
                             : String(repeating: "x", count: (1 << 20) + 1)   // one line without an end
        let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
            $0.transport = { _ in Gabriel.Response(headers: ["Content-Type": "text/event-stream"], body: Data(body.utf8)) }
        }
        let events = try await api.events("live")
        await #expect { for try await _ in events {} } throws: { ($0 as? Gabriel.Error)?.kind == .protocolError }
    }

    @Test func eventsBeforeAnOversizedOneInTheSamePieceAreDelivered() async throws {
        let stream = try await events("data: a\n\nid: 2\ndata: b\n\n" + String(repeating: "x", count: (1 << 20) + 1))
        var events: [Gabriel.ServerSentEvent] = []
        await #expect { for try await event in stream { events.append(event) } } throws: {
            ($0 as? Gabriel.Error)?.kind == .protocolError
        }
        #expect(events == [.init(data: "a"), .init(data: "b", id: "2")])
        #expect(stream.lastEventID == "2")
    }

    @Test func stubTransportRefusesHeaderInjection() async throws {
        await #expect { _ = try await events("data: a\n\n", headers: ["Last-Event-ID": "1\r\nX-A: 1"]) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
    }

    @Test func fieldsAreSplitOnBytesNotCharacters() async throws {
        // ":" or " " followed by a combining mark is one Character, but still a separator
        let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
            $0.transport = { _ in Gabriel.Response(headers: ["Content-Type": "text/event-stream"],
                                                   body: Data("data:\u{301}a\n\ndata: \u{301}b\n\n".utf8)) }
        }
        var events: [Gabriel.ServerSentEvent] = []
        for try await event in try await api.events("live") { events.append(event) }
        #expect(events == [.init(data: "\u{301}a"), .init(data: "\u{301}b")])
    }

    @Test func stubTransportIsNotRetriedAndMustSendAnEventStream() async throws {
        let seen = Recorder()
        let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
            $0.retry = .init(limit: 2, baseDelay: 0)
            $0.transport = { request in
                seen.add(request)
                return request.url.path == "/down" ? Gabriel.Response(status: 503) : Gabriel.Response(body: Data("data: a\n\n".utf8))
            }
        }
        await #expect { _ = try await api.events("down") } throws: { ($0 as? Gabriel.Error)?.status == 503 }
        #expect(seen.requests.count == 1)
        await #expect { _ = try await api.events("json") } throws: { ($0 as? Gabriel.Error)?.kind == .protocolError }
    }

    @Test func expiredTokenIsRefreshedOnce() async throws {
        let store = TokenStore("old")
        let api = Gabriel(baseURL: server.url("/")) {
            $0.auth = .bearer(token: { await store.token }, refresh: { await store.refresh(to: "new") })
        }
        // /auth/new answers 401 to anything but "Bearer new"; after the refresh it is a 200 "ok" text body
        await #expect { _ = try await api.events("auth/new") } throws: { ($0 as? Gabriel.Error)?.kind == .protocolError }
        #expect(await store.refreshes == 1)
    }

    @Test func stubTransportBodyIsReadAsTheStream() async throws {
        let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
            $0.transport = { _ in Gabriel.Response(headers: ["Content-Type": "text/event-stream"],
                                                   body: Data("id: 7\ndata: a\n\nevent: b\ndata: c\n\n".utf8)) }
        }
        var events: [Gabriel.ServerSentEvent] = []
        for try await event in try await api.events("live") { events.append(event) }
        #expect(events == [.init(data: "a", id: "7"), .init(type: "b", data: "c", id: "7")])
    }
}
