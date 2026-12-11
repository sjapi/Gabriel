# HTTP/3

Use QUIC for hosts that serve HTTP/3, with HTTP/2 over TCP as the fallback.

## Overview

HTTP/3 runs HTTP over QUIC, on UDP instead of TCP. Gabriel uses it only when
you ask for it:

```swift
let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
    $0.httpVersion = .http3
}
let user: User = try await api.get("users/42")
```

``Gabriel/Response/httpVersion`` is 30 when HTTP/3 answered.

> Important: HTTP/3 needs the ngtcp2 and nghttp3 libraries (the `CNgtcp2` and
> `CNghttp3` xcframeworks). The releases include them since 0.2.0. With the
> 0.1.0 zips, `.http3` falls back to ``Gabriel/HTTPVersion/automatic``
> without an error: requests use HTTP/2.
> `Gabriel.version` names `ngtcp2` and `nghttp3` when HTTP/3 is available.

## How the fallback works

For each new HTTPS connection, Gabriel starts the QUIC handshake first. When
QUIC fails, or the server has sent nothing after 100 ms (200 ms when the
handshake is slow), a TCP connection with HTTP/2 or HTTP/1.1 starts as well,
and the first one to finish its handshake carries the request. A request
fails only when both fail. On a network that blocks UDP, a new connection
therefore costs up to 200 ms more than with ``Gabriel/HTTPVersion/automatic``;
requests that reuse the connection cost nothing extra.

A certificate or public-key pin that is not trusted ends the request at once
with ``Gabriel/Error/Kind-swift.enum/tls``, on whichever connection finds it
first: it is the same server and certificate on both. Gabriel does not wait
for the other attempt, and does not report the failure as a timeout or a
connection error, which would be retried.

The fallback is chosen again for every new connection; Gabriel does not
remember that a network blocks UDP. Plain `http://` URLs and WebSockets
always use HTTP/1.1.

## When HTTP/3 helps

- **Lossy and mobile networks.** A lost packet holds up only its own stream,
  not every request on the connection as with HTTP/2 over TCP.
- **Changing networks.** The handshake is one round trip, so a new
  connection after the app wakes up or the network changes is ready sooner.
- **Many parallel requests** to one host share one connection, as with HTTP/2.

It does not help with hosts that do not serve HTTP/3 (every new connection
then pays for the attempt), or with large downloads on a good network: QUIC
runs in the app's process, not in the kernel, so it uses more CPU, and more
battery, per byte than TCP. Measure your own API: see the `Benchmarks` folder
in the repository.

## What stays the same

- **Certificates.** QUIC connections are checked through SecTrust, a CA file
  and public-key pinning exactly like TCP ones; see <doc:CertificateTrust>.
- **Connections.** Parallel requests to a host share one QUIC connection, and
  ``Gabriel/Configuration-swift.struct/maxConnectionsPerHost`` limits them as before.
- **0-RTT** (sending a request inside the first handshake packet) is not used:
  such a request can be replayed by an attacker. TLS sessions are still
  resumed: a second connection to a host skips sending and checking the
  certificate, but its handshake still takes one round trip. One limit of
  curl 8.24.0: when the first QUIC address of a new connection fails (for
  example IPv6) and the next one works, that connection makes one extra full
  handshake instead of resuming
  ([curl#24405](https://github.com/curl/curl/issues/24405),
  [#36](https://github.com/sjapi/Gabriel/issues/36)).
- **Alt-Svc.** ``Gabriel/HTTPVersion/automatic`` never switches to HTTP/3 on
  its own, even when a server announces it in an `Alt-Svc` header.

Like every Gabriel connection, QUIC uses BSD sockets and none of the system's
network policy, such as Low Data Mode; see <doc:AppleLimits>.

## Leaving HTTP/3 out

An app that never asks for `.http3` can leave ngtcp2 and nghttp3 out and be
about 0.36 MB smaller (0.16 MB in the download). From 0.3.0 on, a package
that depends on Gabriel in its own `Package.swift` can turn on the `NoHTTP3`
trait in place of the default `HTTP3` one:

```swift
.package(url: "https://github.com/sjapi/Gabriel", .upToNextMinor(from: "0.3.0"),
         traits: ["NoHTTP3"])
```

The app then links a curl built without HTTP/3, and `.http3` works like
``Gabriel/HTTPVersion/automatic`` (HTTP/2) without an error. Turn on exactly
one of the two traits: with none, the build stops with the error "Gabriel
needs the HTTP3 or NoHTTP3 trait"; with both (two packages in one app ask
differently), the linker takes curl from one of the two builds, so `.http3`
may or may not use QUIC.

An Xcode project that adds Gabriel with File > Add Package Dependencies
cannot choose package traits (Xcode 26.3 has no setting for them), so it
always gets the default `HTTP3` trait.
