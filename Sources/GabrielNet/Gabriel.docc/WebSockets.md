# WebSockets

Keep a connection open and exchange messages both ways.

``Gabriel/webSocket(_:query:headers:)`` opens a WebSocket like the verbs open
a request: the path is relative to the base URL (`https` becomes `wss`), and
the handshake carries the client's headers and auth.

```swift
let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
    $0.auth = .bearer(token: { await session.accessToken })
    $0.webSocketPingInterval = 30
}

let socket = try await api.webSocket("chat")    // wss://api.example.com/v1/chat
try await socket.send("hello")
try await socket.send(Data([0x01, 0x02]))

for try await message in socket.messages {
    switch message {
    case .text(let text): print("text:", text)
    case .data(let data): print("\(data.count) bytes")
    }
}
// the loop ends when either side closes the socket
print("closed:", socket.closeCode ?? 0, socket.closeReason ?? "")
```

Messages arrive whole, however the server splits them into frames. A message
larger than 16 MiB closes the socket with code 1009 and an error, and text
that is not valid UTF-8 closes it with 1007.

`send` has no backpressure: it queues the message and returns at once, and
the queue has no limit. When you send a lot, for example a file, pace it
yourself, such as by waiting for the server to confirm each part.

## Closing

Close from anywhere, for example when a screen goes away. Messages already
sent go out first, then the loop that reads ``Gabriel/WebSocket/messages``
ends normally:

```swift
await socket.close()                                  // code 1000
try await socket.close(code: 4000, reason: "logged out")
```

``Gabriel/WebSocket/close(code:reason:)`` throws for a code a client may not
send, such as 1006, and leaves the socket open. Called from a task that is
already cancelled, `close` drops the connection without a close handshake.

When the server closes, the loop also ends normally and
``Gabriel/WebSocket/closeCode`` and ``Gabriel/WebSocket/closeReason`` tell
why. After your own close, the code is the server's answer, or your own code
when the server just closes the connection or does not answer within 2
seconds. Cancelling the task that reads the messages, or releasing the socket,
drops the connection at once without a close handshake.

## Errors

- A server that answers the handshake with another status than 101 makes
  ``Gabriel/webSocket(_:query:headers:)`` throw a ``Gabriel/Error`` of kind
  `.http` with that status. After a 401, a bearer token is refreshed once,
  as for requests.
- ``Gabriel/Configuration/timeout`` limits only the handshake; an open socket
  has no time limit.
- A connection that dies silently, as on a phone that loses its network, is
  noticed only through ``Gabriel/Configuration/webSocketPingInterval``: a PING
  goes out at that interval, and when no PONG arrives within one more
  interval, the messages loop throws an error of kind `.timeout`. Without it,
  a dead connection can look open for a long time. When the client sees that
  the network is gone, it closes every socket at once with kind `.receive`
  and code 1006 (see <doc:ErrorsAndRetries>). Large messages are sent in
  pieces of 64 KiB, so a PING never waits behind a whole message.
- A connection lost without a close handshake throws kind `.receive`.
- A server that breaks the protocol (a wrong handshake, an invalid close
  code, text that is not UTF-8, a message over 16 MiB) makes the loop throw
  kind `.protocolError`; ``Gabriel/WebSocket/closeCode`` is then 1002, 1007 or
  1009. A handshake whose `Sec-WebSocket-Accept` does not match throws kind
  `.http` with status 101.

Gabriel never reconnects: what to resend and how long to wait depends on the
app. Open a new socket when the loop throws, with a growing delay between
attempts. iOS suspends sockets soon after an app leaves the foreground (see
<doc:AppleLimits>), so expect to reconnect when it comes back.

WebSockets always use HTTP/1.1, also when the server offers HTTP/2, and each
one keeps a connection of its own. Sockets do not count toward
``Gabriel/Configuration/maxConnectionsPerHost``: open sockets never hold up
requests to the same host, and there is no limit on sockets. Compression
(permessage-deflate) is not supported.
