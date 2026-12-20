# Errors and Retries

One error type, and retries that are safe by default.

## One error to catch

Every failure is a ``Gabriel/Error``. Its ``Gabriel/Error/kind-swift.property`` says what
happened: `.http` when the server answered with a status outside 200..<300,
`.decoding` when a successful response is not the type you asked for (the
message names the key path, and ``Gabriel/Error/response`` holds the body),
or a transport problem such as `.timeout`, `.connect` or `.tls`.

```swift
do {
    let user: User = try await api.get("users/42")
} catch let error as Gabriel.Error where error.status == 404 {
    showNotFound()
} catch let error as Gabriel.Error where error.kind == .http {
    let problem = try? error.decode(APIProblem.self)   // the server's error body
    show(problem?.message ?? "\(error)")
} catch {
    show("\(error)")                                   // "timeout: ...", "HTTP 500: ..."
}
```

Cancelling the task cancels the transfer and throws `CancellationError`.

## Retries

These requests are repeated automatically, up to 2 times:

- methods that are safe to repeat: GET, HEAD, PUT, DELETE, OPTIONS, TRACE,
  and POST or PATCH that carry an `Idempotency-Key` header;
- after statuses 408, 429, 500, 502, 503 and 504, or a lost connection.

The wait grows exponentially with random jitter, so many clients do not hit a
recovering server at the same moment. A `Retry-After` header is honoured, up
to ``Gabriel/Retry/maxRetryAfter`` (60 seconds); a longer one returns the error.

```swift
let api = Gabriel(baseURL: url) {
    $0.retry = Gabriel.Retry(limit: 4, baseDelay: 0.5)
}
let once = Gabriel(baseURL: url) { $0.retry = .none }
```

Over HTTP/2, a request the server did not process is sent again on a new
connection, whatever its method, up to 5 times: when the server refuses the
stream (`REFUSED_STREAM`), or closes the connection with a graceful `GOAWAY`
that names an earlier stream as its last. These retries take the place of the
ones above: when all 6 attempts fail, `.receive` is thrown at once. A stream
reset for any other reason, or a `GOAWAY` with an error code, throws
`.protocolError` and is not repeated: the server may have acted on the request.

A POST is never repeated on its own: the server may have created the order
already. Send an idempotency key if your API supports one:

```swift
try await api.post("orders", body: .json(order), headers: ["Idempotency-Key": order.id])
```

## When the network changes

A connection often says nothing when its network is gone, as when an iPhone
leaves Wi-Fi for cellular, so a request on it would wait for its whole timeout.
Each client watches the network and, when the network or an interface its
connections may use is gone (any that was the preferred one since the last such
reset; losing one that was only available, as cellular on Wi-Fi, keeps them),
closes them all. Requests in flight then fail with `.receive`
and the message "the network changed", and the safe ones are retried as above,
on a new connection. Open WebSockets close too: their messages loop throws
kind `.receive` and ``Gabriel/WebSocket/closeCode`` is 1006; open a new socket.
The reset also drops the saved TLS sessions, so the next connection to each
server does a full TLS handshake. Joining Wi-Fi while on cellular, or a VPN
coming up, closes nothing: the old connections still work. C:
`gab_client_reset_connections`.
