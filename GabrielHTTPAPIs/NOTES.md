# GabrielHTTPAPIs

`GabrielHTTPClient` conforms to `HTTPClient` from the proposed Swift HTTP API
([apple/swift-http-api-proposal](https://github.com/apple/swift-http-api-proposal),
pinned to a commit). It is a prototype, and a package of its own: the proposal
needs Swift 6.4, and Gabriel's own `Package.swift` stays on 6.2 without it.

```swift
import GabrielHTTPAPIs

var configuration = Gabriel.Configuration()
configuration.httpVersion = .http3
let client = GabrielHTTPClient(configuration: configuration)
```

## Running it

The proposal's API is `@available(anyAppleOS 27.0, *)`: it needs macOS 27 or
iOS 27 (Xcode 27.3 brings Swift 6.4.4 and the iOS 27 simulators). Then:

```sh
cd GabrielHTTPAPIs
swift build
swift test
```

On macOS 26, `swift test` builds but skips every test ("Requires anyAppleOS
27.0"). Built for macOS 27 (`--build-system native`, as the 26.2 SDK has no 27
target) and run with the Swift 6.4 toolchain's runtime on
`DYLD_LIBRARY_PATH`, the tests do run; macOS 26's own runtime crashes in them.

Gabriel's CI does not build this package or run its tests: its runners have no
Swift 6.4. Green checks there are about `CGabriel` and `GabrielNet` only.

## How it maps onto the C client

- Response body: `on_data` fills a buffer that the `Reader` empties, all of it
  on each read. Past 256 KiB, `gab_client_pause_response` pauses the response
  until the next read; over HTTP/2 and HTTP/3 only that stream waits.
- Request body: `body_stream` with `gab_client_write_body`. Each write returns
  once curl has taken it (`on_body_wanted`), so one write at a time is held in
  memory. Without `knownLength` HTTP/1.1 sends the body chunked, and the
  writer's final element goes out as trailers (`gab_client_end_body`).
- Sending the body again: when curl asks for bytes already written (a 307 or
  308, or a request sent again on a new connection), the producer of the old
  attempt is cancelled and its writer throws; once it has returned, the
  producer runs again from the start. Curl sends a body
  again only from its start (Gabriel never resumes an upload), so
  `produce(offset:into:)` of a seekable body gets offset 0 as well. The
  producer must write the same bytes on every run: in a narrow race a write of
  the old attempt is taken into the new one, and the client then skips the
  bytes it covered.
- Leaving the response handler early, or cancelling the task, cancels the
  transfer; `perform` returns only after its `on_complete`.
- Errors are `Gabriel.Error` (`.timeout`, `.connect`, `.tooManyRedirects`,
  ...), `CancellationError`, or the producer's own error.

## Limits

- Conformance cases left out: `testBasicCookieSetAndUse` (Gabriel has no
  cookie store; a request sends the `Cookie` header it has), `testETag`
  (no HTTP cache) and `testBadHTTPCase`. The last is curl's, not Gabriel's:
  curl reads a status line with `Http/1.1`, any case, as HTTP/1.1, where the
  test wants an error; it stays left out as long as curl does so.
- Brotli is not built into Gabriel's curl (`CURL_BROTLI=OFF` in
  `scripts/build-deps.sh`; gzip and deflate are): the conformance case
  `testBrotli` passes, but with its known issue, as the server answers
  without `Content-Encoding: br`.
- Request trailers need HTTP/1.1: curl sends them only after a chunked body.
  Over HTTP/2 and HTTP/3 a request that ends its body with trailers fails with
  `.send` when curl read the end of that body, and only once its whole response
  has arrived: the response handler may already have read all of it when
  `perform` throws. When curl did not read it (a response that came first, or a
  303 that turned the request into GET), the trailers are dropped without an
  error.
- The response head comes with the first byte of its body, or at the end when
  there is none: Gabriel follows redirects itself. So a request body that
  waits for the head of a response that waits for that body never ends (until
  the timeout); one that waits for bytes of the response body works.
- `perform` returns only once the body's producer has returned. It is
  cancelled when the request ends, and a writer's calls throw then; but a
  producer that waits on something of its own that ignores cancellation
  keeps `perform` from returning until that wait ends. In the same way it
  holds up a body sent again.
- A response that is complete before the request body ends the request, and
  the rest of the body is not sent, also when the producer is still writing:
  a 2xx does not say that the server got all of it. Not so a chunked 2xx response over
  HTTP/1.1: curl does not tell Gabriel that its last chunk came, so the
  reader's end waits for the producer, or for the timeout.
- `RequestOptions.timeout` limits the whole request, reading the body included
  (Gabriel's request timeout), not a stall.
- `Gabriel`'s network watch (connections dropped when the path changes) is
  internal to `GabrielNet`; this client does not have it.
