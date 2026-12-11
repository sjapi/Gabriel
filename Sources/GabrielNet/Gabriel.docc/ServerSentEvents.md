# Server-Sent Events

Receive a live stream of events over plain HTTP.

Many APIs push updates as server-sent events: a long `GET` whose response is
`text/event-stream`. ``Gabriel/events(_:query:headers:)`` opens one and gives
the events as an async sequence:

```swift
for try await event in try await api.events("live/scores") {
    switch event.type {
    case "goal": print("Goal:", event.data)
    default: print(event.data)
    }
}
```

The call returns once the server answers, so an error status throws at once.
Each ``Gabriel/ServerSentEvent`` has the `event:` type ("message" when the
server names none), the `data:` lines joined with a line break, and the last
`id:` the server sent. Leaving the loop cancels the request, also when you
keep the stream to read ``Gabriel/EventStream/lastEventID`` afterwards. A
stream can be iterated once: a second loop over it ends at once. Cancelling the
loop's task ends the loop without an error, as when the server closes the
stream. A stream you keep but never loop over keeps reading until you release it.

Events that arrive while the loop body is busy wait in memory until the loop
reaches them, as with ``Gabriel/stream(for:)``. There is no limit: a loop that
stays slower than the server makes them pile up, so keep the work in the loop
short or hand it off.

The stream is not opened again on its own. To resume after the connection
ends, open it again with ``Gabriel/EventStream/lastEventID`` as the
`Last-Event-ID` header, and the server can send only what was missed. Wait
``Gabriel/EventStream/retry`` first when the server set it. Both follow the
events the loop has reached, also an `id:` or `retry:` that came without an
event, so read them when the loop ends or throws:

```swift
var lastID: String?
var wait = Duration.seconds(3)
while !Task.isCancelled {
    let headers = lastID.map { ["Last-Event-ID": $0] } ?? [:]
    do {
        let events = try await api.events("live/scores", headers: headers)
        defer { lastID = events.lastEventID; wait = events.retry ?? wait }
        for try await event in events {
            print(event.data)
        }
    } catch is CancellationError {
        break
    } catch {
        print("Stream failed:", error)
    }
    try await Task.sleep(for: wait)
}
```

The request is not retried and has no timeout: only `Configuration.connectTimeout`
applies, also while it waits for the server to answer.
A connection that goes quiet without closing, because the server hangs or the
network drops without notice, keeps the loop waiting: comments that servers
send as a heartbeat are not delivered as events, and TCP notices a lost peer
only after minutes, if at all. To give up sooner, cancel the task that runs
the loop, for example when no event has come for longer than the server's
usual quiet time. An error status reads at most 64 KiB of the body, for at
most ``Gabriel/Configuration/timeout`` (10 seconds when it is 0).

An event larger than 1 MiB ends the stream with a `.protocolError`, after the
events before it. In tests, a stub ``Gabriel/Transport`` works here too: its
whole body is read as the stream, and its response needs a
`Content-Type: text/event-stream` header.
