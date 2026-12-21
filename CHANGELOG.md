# Changelog

All notable changes to Gabriel are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). Tags have no "v"
prefix: `0.1.0`.

While the version is 0.x, the public API can still change: a breaking change
bumps the minor version (0.1.0 to 0.2.0), and everything else bumps the patch
version (0.1.0 to 0.1.1). Depend on `.upToNextMinor(from: "0.1.0")` to get
fixes without breaking changes.

## [Unreleased]

### Added

- C: `gab_client_pause_response` pauses and resumes the response body of a running
  request, so that a reader slower than the network holds it up instead of buffering
  it all: while paused, `on_data` is not called and curl stops reading. Over HTTP/2
  and HTTP/3 only that request's stream waits.
- C: `gab_callbacks.on_trailers` passes the trailer fields that follow a response
  body (HTTP/1.1 chunked, HTTP/2, HTTP/3), just before `on_complete`. Without it,
  trailers are dropped as before.
- C: request bodies written while the request runs. With `gab_request.body_stream`,
  `gab_callbacks.on_body_wanted` asks for the bytes from an offset (with the task,
  as it can come before `gab_client_start` returns), and `gab_client_write_body`
  and `gab_client_end_body` give them, one write at a time (backpressure). A body
  of unknown length goes out chunked over HTTP/1.1, where trailer fields can follow
  it. A redirect that keeps the body, or a request curl sends again on a new
  connection, asks for it again from 0. A response that is complete before the body
  ends the request, and the rest of the body is not sent, except after a chunked 2xx
  one over HTTP/1.1. Headers that contradict
  the body's framing (`Transfer-Encoding`, another `Content-Length`) are refused.
- C: `gab_request.tls_min` and `tls_max` choose the lowest and highest TLS version
  of a request (`GAB_TLS_1_2`, `GAB_TLS_1_3`); 0 keeps the default, TLS 1.2 and up.
- `GabrielHTTPAPIs/`, a package of its own: `GabrielHTTPClient`, a prototype client
  for the proposed Swift HTTP API (Swift 6.4, macOS and iOS 27). See its `NOTES.md`.

### Changed

- C: `gab_callbacks` has new last fields, `on_trailers` and `on_body_wanted`, and
  `gab_request` new last fields, `body_stream`, `tls_min` and `tls_max`, so build
  again against the new header. Code that sets the fields by name, or starts from
  `{0}`, builds as before; Swift code that calls the memberwise `gab_callbacks(...)`
  init needs `on_trailers: nil, on_body_wanted: nil`.
- Trailer fields of a response are never passed as header fields. Before, those of
  a response with an empty body (HTTP/1.1 chunked, HTTP/2, HTTP/3) came with its
  headers (in `on_response`, and in a `GabrielNet` response's `headers`); now they
  go to `on_trailers`, or are dropped without it, as for any other body.

## [0.4.0] - 2026-12-21

This release is 0.4.0, not 0.3.1: the changes below under "Changed" can
break code that built with 0.3.0.

### Added

- Uploads: `Gabriel.upload(_:method:query:body:headers:progress:)` sends a body
  and reports progress as its bytes go out. The new body `.file(_:contentType:)`
  sends a file read from disk in pieces, with every verb, so a large video does
  not need its size in memory. Low level: `Request.bodyFile` and
  `data(for:uploadProgress:)`. See the article "Downloads and Uploads".
- Each client watches the network and closes its connections when the network,
  or an interface they may use (one that was the preferred one), is gone, as
  when an iPhone leaves Wi-Fi for cellular. Before, a request on such a
  connection waited for its whole timeout (60 s by default). Requests in flight fail with `.receive`, and the safe ones
  are retried on a new connection. Open WebSockets close too, with kind
  `.receive` and code 1006. The saved TLS sessions are dropped as well, so the
  next connection to each server does a full TLS handshake.
- C: `gab_client_reset_connections` closes every connection after the network is
  gone, so that a request does not wait for its whole timeout on a connection
  that says nothing. Running requests fail with `GAB_ERR_RECEIVE`, and
  WebSockets close with `GAB_ERR_RECEIVE` and code 1006. The TLS session cache
  is dropped, so the next connection does a full handshake.
- C: `gab_request.body_file` sends a file as the body. It is read from disk in
  pieces while it is sent, so a large upload does not need its size in memory.
  `gab_callbacks.on_upload_progress` reports the body bytes sent, for a file or
  a body in memory.

### Changed

- `Gabriel.Body` has a new case, `.file`: a `switch` over it with no `default`
  needs one more case.
- C: two structs have a new last field, so build again against the new header:
  both are larger. `gab_request` has `body_file`; code that starts from
  `gab_request_make()`, or sets the fields by name, builds as before, and Swift
  code that calls the memberwise `gab_request(...)` init needs `body_file: nil`.
  `gab_callbacks` has `on_upload_progress`; code that sets the fields by name,
  or starts from `{0}`, builds as before, and Swift code that calls the
  memberwise `gab_callbacks(...)` init needs `on_upload_progress: nil`.

### Known issues

- Still with curl 8.24.0: an HTTP/3 connection whose first QUIC address fails
  makes one extra full TLS handshake instead of resuming the session. Requests
  still work. [curl#24405](https://github.com/curl/curl/issues/24405),
  [#36](https://github.com/sjapi/Gabriel/issues/36).

## [0.3.0] - 2026-12-13

This release is 0.3.0, not 0.2.1: the changes below under "Changed" can
break code that built or worked with 0.2.0. It also fixes security problems
in 0.2.0 (header injection and headers sent on redirects), so update.

### Added

- Server-sent events: `Gabriel.events(_:query:headers:)` returns the events of a
  `text/event-stream` response as a `Gabriel.EventStream`, an async sequence of
  `Gabriel.ServerSentEvent` that also keeps the last event ID and the reconnection
  time the server asked for.
- The package trait `NoHTTP3`: turned on in place of the default `HTTP3`
  trait (by a package that depends on Gabriel in its `Package.swift`; Xcode
  projects cannot choose traits), it links a curl built without ngtcp2 and nghttp3 (the new
  `CCurlNoHTTP3` xcframework). The app is about 0.36 MB smaller (0.16 MB
  compressed), and `.http3` works like `.automatic`. See the HTTP/3 article.

### Changed

- Header values with CR, LF or another control character but tab, header names or
  methods that are not HTTP tokens, and a NUL anywhere in them are refused
  (`.invalidArgument`; C: `gab_client_start` and `gab_ws_open` return 0) instead of
  being sent as extra header lines or cut short. A `Configuration.userAgent` with such
  a character makes every request throw `.invalidArgument` (C: `gab_client_create`
  returns NULL). The check runs in Swift before the transport, so a stub
  `Configuration.transport` refuses the same requests as the network.
- Multipart part `name` and `filename` values are encoded as browsers do: `"`, CR
  and LF are sent as `%22`, `%0D` and `%0A` (a CRLF used to become a space, and a
  lone CR or LF could add lines to the part's header). Other control characters,
  NUL included, are percent-encoded too. A part `contentType` with a control
  character other than tab fails the request with `.invalidArgument`.
- A header whose value is empty, or only spaces and tabs, is now sent as an empty
  header (`X-Name:`), in Swift and in C (`gab_header`). Before, curl read such a
  header as "remove this header": it was not sent, and curl also left out its own
  header of that name. So `""` for `Accept`, `Expect` or `User-Agent` used to
  remove curl's `Accept: */*`, `Expect: 100-continue` or user agent line; now it
  sends that header with an empty value. The empty header still takes the place
  of curl's own header of that name, so `Expect: ""` still keeps curl from sending
  `Expect: 100-continue`. An empty `Host`, `Content-Length` or `Transfer-Encoding`
  is refused (`.invalidArgument`; C: `gab_client_start` and `gab_ws_open` return
  0): it would break the request, or send a second, empty framing header next to
  curl's own `Content-Length`. There is no longer a way to remove a header that
  curl adds on its own. A header you set yourself is left out by not setting it,
  or with `Request.setValue(nil, forHeader:)`.
- A successful response whose body does not decode into the type asked for now
  throws `Gabriel.Error` of the new kind `.decoding`, with the response and a message
  that names the failing key path, instead of a bare `DecodingError`. A `catch` for
  `DecodingError` no longer catches it, and a `switch` over `Gabriel.Error.Kind`
  needs the new case.
- Security: a request to an `https` URL no longer follows a redirect to plain
  `http`; it fails with `.protocolError` (C: `GAB_ERR_PROTOCOL`). Before, such a
  redirect sent most of the request's headers, such as an API key in a custom
  header, unencrypted. Redirects from `http` to `https`, and between `https` URLs,
  are still followed, with the header rules of the next entry.
- Security: after a redirect to another origin (another scheme, host or port),
  the request sends only these of the headers you set: `Accept`,
  `Accept-Language`, `Content-Language`, `Range`, `If-Range`, `If-None-Match`,
  `If-Modified-Since`, `If-Match`, `If-Unmodified-Since`, `Last-Event-ID`,
  `Cache-Control`, and `Content-Type` and `Content-Encoding` while a body is
  still sent. `Authorization`, `Cookie`, an API key in a custom header such as
  `X-API-Key`, and every other header are left out. They stay left out on every
  later redirect of the request, even one back to the first origin. Before, curl
  kept every header but `Authorization` and `Cookie`, which it dropped when the
  host, port or scheme changed. A change of scheme counts as another origin: a
  redirect from `http` to `https` on the same host now drops `X-API-Key` too, so
  use an `https` base URL. Redirects within the same origin keep every header,
  and the user agent of the configuration is always sent. A 307 or 308 redirect
  still sends the body again to the new origin, as browsers do, so a secret in
  a body goes with it. Gabriel now follows redirects itself instead of letting
  curl do it; `maxRedirects` (C: `max_redirects`), the redirect count in the
  metrics, the final URL and a timeout for the whole chain work as before.
- Redirects now follow the browser rules. Only 301, 302, 303, 307 and 308 are
  followed; a 300 or 304 with a `Location` is returned instead of followed. 301
  and 302 turn `POST` into `GET`, and 303 turns every method but `GET` and `HEAD`
  into `GET`. That `GET` has no body and none of the headers that describe it
  (`Content-Type`, `Content-Length` and the like). Other redirects (307, 308, and
  301 or 302 for a method other than `POST`) send the same method and body
  again. Before, the method stayed the same on every redirect: a `POST` answered
  with 303 went out again as a `POST` without its body, and a `PUT` answered with
  301 or 302 lost its body. The body of a redirect is no longer read in full:
  after 64 KiB Gabriel stops reading it and follows the redirect, and a redirect
  body that does not decode no longer fails the request.
- A client makes its WebSocket multi handle only for its first WebSocket, so an
  HTTP-only client uses one fewer curl multi handle and socket pair and does
  not poll it.
- OpenSSL is built without finite-field Diffie-Hellman (DHE), CMAC and
  source file names in its errors: about 0.15 MB less in an iOS app.
  Servers that offer only DHE key exchange, and no ECDHE, can no longer be
  reached. URLSession cannot reach them either by default: Apple's App
  Transport Security requires ECDHE key exchange.

### Fixed

- A body from `Gabriel.stream(for:)` no longer fails with `CancellationError` when
  nothing else keeps the client alive: the stream now holds the client until it ends.
- With `.http3`, a request that meets a connection the server has just closed is
  sent again on a new connection instead of failing with a send error.

### Security

- Header injection through header values, names, methods, the user agent and
  multipart names, headers sent unencrypted after a redirect from `https` to
  `http`, and headers sent to another origin after a redirect: see the first
  entries and the entries marked "Security" under Changed. 0.2.0 and earlier
  have these problems.

### Known issues

- Still with curl 8.24.0: an HTTP/3 connection whose first QUIC address fails
  makes one extra full TLS handshake instead of resuming the session. Requests
  still work. [curl#24405](https://github.com/curl/curl/issues/24405),
  [#36](https://github.com/sjapi/Gabriel/issues/36).

## [0.2.0] - 2026-12-11

### Added

- HTTP/3 over QUIC: `Gabriel.HTTPVersion.http3` (C: `GAB_HTTP_3`) tries QUIC
  first and falls back to HTTP/2 or HTTP/1.1 over TCP when QUIC fails or gets
  no answer within 100-200 ms. `.automatic` is unchanged and never uses QUIC.
- ngtcp2 and nghttp3, built from pinned sources like the other libraries, as
  the new `CNgtcp2` and `CNghttp3` xcframeworks. The CVE check covers them.
- A daily CVE check of the pinned libraries (`scripts/check-cves.py`, OSV and
  each project's own advisories) that opens one issue per CVE; see
  [SECURITY.md](SECURITY.md).
- A daily workflow that opens a pull request for each pinned library with a
  newer release, and [docs/UPDATING.md](docs/UPDATING.md) with the whole
  procedure. `scripts/update-deps.sh curl` updates one library, and
  `scripts/build-deps.sh` builds again only what changed.

### Changed

- The libraries are built for size: linked into an iOS app they add about
  3.4 MB instead of 5.6 MB (1.6 MB instead of 2.8 MB compressed). Every C
  library is compiled with `-Os`, and the parts that Gabriel does not use are
  left out:
  - OpenSSL has no SM2, SM3, SM4, GOST, ARIA, Camellia, SEED, 3DES, RC4, DSA
    or other old algorithms. A server that offers only those cannot be reached.
  - curl has no proxy support. A proxy from the `http_proxy`, `HTTPS_PROXY` or
    `ALL_PROXY` environment variables is no longer used (it was on macOS).
  - A user and password inside a URL (`https://user:password@host`) are no
    longer sent as Basic authentication: use `auth = .basic(user:password:)`.
- `Gabriel.HTTPVersion` has a new case, `.http3`: an exhaustive `switch` over
  it no longer compiles without a `.http3` branch or a `default`.
- `.http3` needs a release whose zips include `CNgtcp2` and `CNghttp3`. With the
  0.1.0 zips it works like `.automatic` (HTTP/2), without an error.

### Security

- curl 8.24.0 (was 8.23.0). It fixes 19 CVEs: 5 Medium (CVE-2026-111483,
  CVE-2026-111484, CVE-2026-111952, CVE-2026-111954, CVE-2026-115528) and 14
  Low. Many of them are in parts that Gabriel does not build (GnuTLS, wolfSSL,
  Schannel, SCP, proxies, cookies). See the
  [curl security page](https://curl.se/docs/security.html).

### Known issues

- With curl 8.24.0, an HTTP/3 connection whose first QUIC address fails (for
  example IPv6) and whose next address works makes one extra full TLS
  handshake instead of resuming the session. Requests still work.
  [curl#24405](https://github.com/curl/curl/issues/24405),
  [#36](https://github.com/sjapi/Gabriel/issues/36).

## [0.1.0] - 2026-12-07

First release.

### Added

- C99 core (`CGabriel`, `gabriel.h`): one network thread driving the libcurl
  multi interface, with timing for every phase of a request and public-key
  pinning. curl, OpenSSL and nghttp2 are built from pinned sources (`deps.lock`).
- Swift API (`GabrielNet`): async/await verbs, typed JSON, auth with token
  refresh, retries with backoff, form and multipart bodies, downloads and
  streaming.
- HTTP/2 over TLS (ALPN) with parallel requests multiplexed on one connection.
- WebSockets in the C and Swift APIs.
- TLS certificates checked with the system trust store (Apple SecTrust).
- OpenSSL, curl and nghttp2 symbols are hidden, so an app does not export them.
- Prebuilt xcframeworks on the GitHub release: adding the package needs no build
  step. iOS device (arm64), iOS simulator (arm64, x86_64) and macOS (arm64, x86_64).
- Privacy manifest (`PrivacyInfo.xcprivacy`).
- Documentation at https://sjapi.github.io/Gabriel/ and benchmarks against
  URLSession in [Benchmarks](Benchmarks/README.md).

[Unreleased]: https://github.com/sjapi/Gabriel/compare/0.4.0...HEAD
[0.4.0]: https://github.com/sjapi/Gabriel/compare/0.3.0...0.4.0
[0.3.0]: https://github.com/sjapi/Gabriel/compare/0.2.0...0.3.0
[0.2.0]: https://github.com/sjapi/Gabriel/compare/0.1.0...0.2.0
[0.1.0]: https://github.com/sjapi/Gabriel/releases/tag/0.1.0
