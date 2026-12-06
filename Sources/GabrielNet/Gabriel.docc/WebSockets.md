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
larger than 16 MiB closes the socket with code 1009 and an error.

## Closing

Close from anywhere, for example when a screen goes away. Messages already
sent go out first, then the loop that reads ``Gabriel/WebSocket/messages``
ends normally:

```swift
await socket.close()                                  // code 1000
try await socket.close(code: 4000, reason: "logged out")
```

When the server closes, the loop also ends normally and
``Gabriel/WebSocket/closeCode`` and ``Gabriel/WebSocket/closeReason`` tell
why. Cancelling the task that reads the messages, or releasing the socket,
drops the connection at once without a close handshake.

## Errors

- A server that answers the handshake with another status than 101 makes
  ``Gabriel/webSocket(_:query:headers:)`` throw a ``Gabriel/Error`` of kind
  `.http` with that status. After a 401, a bearer token is refreshed once,
  as for requests.
- ``Gabriel/Configuration/timeout`` limits only the handshake; an open socket
  has no time limit.
- A connection that dies silently, as on a phone that loses its network, is
  only noticed by sending. With ``Gabriel/Configuration/webSocketPingInterval``
  set, a PING goes out at that interval, and when no PONG arrives before the
  next one, the messages loop throws an error of kind `.timeout`.
- A connection lost without a close handshake throws kind `.receive`.

Gabriel never reconnects: what to resend and how long to wait depends on the
app. Open a new socket when the loop throws, with a growing delay between
attempts. iOS suspends sockets soon after an app leaves the foreground (see
<doc:AppleLimits>), so expect to reconnect when it comes back.

WebSockets always use HTTP/1.1, also when the server offers HTTP/2, and each
one keeps a connection of its own, counted in
``Gabriel/Configuration/maxConnectionsPerHost``. Compression
(permessage-deflate) is not supported.
