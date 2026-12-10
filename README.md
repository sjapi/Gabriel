# Gabriel

![Gabriel](.github/social-preview.jpg)

[![CI](https://github.com/sjapi/Gabriel/actions/workflows/ci.yml/badge.svg)](https://github.com/sjapi/Gabriel/actions/workflows/ci.yml)
[![CVE check](https://github.com/sjapi/Gabriel/actions/workflows/cve.yml/badge.svg)](https://github.com/sjapi/Gabriel/actions/workflows/cve.yml)
[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fsjapi%2FGabriel%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/sjapi/Gabriel)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fsjapi%2FGabriel%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/sjapi/Gabriel)

**Networking for iOS and macOS.** Named after the archangel who carried messages.

A small, fully open-source HTTP client: a C API on top of
libcurl, OpenSSL, nghttp2, ngtcp2 and nghttp3 built from source, plus a thin Swift
async/await layer. HTTPS uses HTTP/2 when the server offers it, and HTTP/3 (QUIC)
when asked for.

| Layer | What |
|---|---|
| `GabrielNet` (Swift) | `import GabrielNet`, then `Gabriel(baseURL:)` with `get`, `post`, `download`, … |
| `CGabriel` (C) | `gabriel.h`, `gab_*`: one network thread driving the libcurl multi interface |
| `CCurl`, `COpenSSL`, `CNghttp2`, `CNgtcp2`, `CNghttp3` | xcframeworks built from `Vendor/curl`, `Vendor/openssl`, `Vendor/nghttp2`, `Vendor/ngtcp2` and `Vendor/nghttp3`, prebuilt on each release |

TLS certificates are verified with the system trust store (Apple SecTrust)
unless a CA file is configured. Certificate pinning is supported.

## Documentation

https://sjapi.github.io/Gabriel/: guides (getting started, authentication,
errors and retries, testing, downloads, Apple platform limits, C API) and the
full Swift and C reference. Build it locally with `scripts/docs.sh --serve`.

### For AI agents

- Using Gabriel in an app: point the agent at
  [llms.txt](https://sjapi.github.io/Gabriel/llms.txt) (index) or
  [llms-full.txt](https://sjapi.github.io/Gabriel/llms-full.txt) (all guides,
  the whole Swift API and the C header in one Markdown file). Remind it that
  the module is `GabrielNet`: `import GabrielNet`.
- Working on Gabriel itself: agents read [AGENTS.md](AGENTS.md) (Claude Code
  through the `CLAUDE.md` link): how to build, test and document changes.

## Why

URLSession is closed source and works only on Apple platforms. Gabriel is
transparent instead: the whole HTTP and TLS stack is open source, pinned in
`deps.lock` and built from source. The C API stays the same on any platform
and can be called from any language. It reports timing for every phase of a
request (DNS, connect, TLS, first byte, total) and supports public-key pinning.

## Limitations on Apple platforms

Gabriel talks to the network through BSD sockets, not through Apple's
networking stack, so it gets none of the system's networking policy:

- **Background.** iOS suspends an app soon after it leaves the foreground, and
  then its sockets stop. There are no background transfers like URLSession's
  background sessions, which a system daemon runs. Wrap work that must finish
  in `beginBackgroundTask` (about 30 seconds).
- **Cellular and VPN On Demand.** BSD sockets do not turn on the cellular radio
  or start a VPN On Demand connection by themselves.
- **Proxies.** There is no proxy support: the system proxy and PAC settings
  are not read, and neither are the `http_proxy` and `HTTPS_PROXY` environment
  variables.
- **Low Data Mode.** Constrained and expensive networks are not taken into
  account (URLSession's `allowsConstrainedNetworkAccess` has no counterpart).
- **App Transport Security** does not apply. TLS is checked by Gabriel itself:
  the system trust store through SecTrust, or a CA file, plus optional pinning.
- **HTTP/3** is used only with `httpVersion = .http3` (QUIC first, HTTP/2 over
  TCP as the fallback). URLSession also discovers it through `Alt-Svc` headers
  and DNS HTTPS records; Gabriel does not. It needs the `CNgtcp2` and `CNghttp3`
  xcframeworks, which the releases have since 0.2.0 (with 0.1.0, `.http3`
  falls back to HTTP/2 without an error).
- **TLS algorithms.** OpenSSL is built with what HTTPS servers use today: TLS 1.2
  and 1.3 with AES, ChaCha20-Poly1305, RSA, ECDSA and Ed25519. To keep the app
  small it has no SM2, SM3, SM4, GOST, ARIA, Camellia, SEED, 3DES, RC4 or DSA,
  and no TLS 1.0 or 1.1: a server that offers only those cannot be reached.
- **App size.** curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 are linked statically.
  The static archives are about 8 MB per architecture before linking; linked
  into an iOS app they add about 3.4 MB (1.6 MB compressed). Check the size of
  your release build.
- **Export compliance.** The App Store asks about encryption. Standard HTTPS
  usually qualifies for the exemption.

## Installation

In Xcode: File > Add Package Dependencies, `https://github.com/sjapi/Gabriel`.
In `Package.swift`:

```swift
.package(url: "https://github.com/sjapi/Gabriel", .upToNextMinor(from: "0.2.0")),
// target dependency
.product(name: "GabrielNet", package: "Gabriel"),   // or "CGabriel" for the C API
```

curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 come prebuilt as xcframeworks attached to the
release (iOS 17+, macOS 14+; arm64, and x86_64 for the simulator and macOS),
so there is no build step. While the version is 0.x, a breaking change bumps
the minor version: see [CHANGELOG.md](CHANGELOG.md).

## Working on Gabriel

```sh
git submodule update --init --checkout --depth 1 Vendor/curl Vendor/openssl Vendor/nghttp2 Vendor/ngtcp2 Vendor/nghttp3
brew install cmake
scripts/build-deps.sh      # writes Artifacts/*.xcframework
swift test
```

With `Artifacts/` present the package uses it instead of the release zips.
`GABRIEL_LOCAL_DEPS=1` forces the local build, `GABRIEL_LOCAL_DEPS=0` the
release zips. A release is `scripts/release.sh X.Y.Z`: see [AGENTS.md](AGENTS.md).

## Updating curl, OpenSSL, nghttp2, ngtcp2 and nghttp3

```sh
scripts/update-deps.sh --check  # lists the libraries that have a newer release
scripts/update-deps.sh curl     # pins curl to its latest release tag, writes deps.lock
scripts/build-deps.sh           # rebuilds curl only (and what is built on the changed library)
swift test                      # host tests (set GABRIEL_OFFLINE=1 to skip the live TLS tests)
xcodebuild test -scheme Gabriel-Package -destination 'platform=iOS Simulator,name=iPhone 17'
git add Vendor/curl deps.lock THIRD_PARTY_NOTICES.md && git commit
```

A daily CVE check (`scripts/check-cves.py`) looks up the pinned versions in OSV and
the projects' own advisories and opens an issue for each finding: see [SECURITY.md](SECURITY.md).
A daily workflow opens a pull request for each library with a newer release.
The whole procedure, with what to check before merging: [docs/UPDATING.md](docs/UPDATING.md).

## Usage

```swift
import GabrielNet

let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
    $0.auth = .bearer(token: { await store.token }, refresh: { try await store.refresh() })
    $0.decoder.keyDecodingStrategy = .convertFromSnakeCase   // if the API uses snake_case
}

let user: User = try await api.get("users/42")
let found: [User] = try await api.get("users", query: ["q": "anna", "page": 2])
let made: User = try await api.post("users", body: .json(NewUser(name: "Anna")))
try await api.delete("users/42")

let page = try await api.get("feed")              // Gabriel.Response: status, headers, text, decode(_:)
let next = page.link(rel: "next")                 // pagination through the Link header
try await api.download("files/big.zip", to: file) { received, total in }
```

What happens on every call:

- **Errors.** A status outside 200..<300 throws `Gabriel.Error` with the response.
  `try error.decode(APIError.self)` reads the server's error body.
- **Retries.** GET, HEAD, PUT and DELETE (and POST with an `Idempotency-Key`
  header) are repeated up to 2 times on 408, 429, 500, 502, 503, 504 and on
  connection failures, with exponential backoff and jitter. `Retry-After` is
  honoured up to 60 s. Change with `$0.retry = .init(...)` or `.none`.
- **Auth.** `.bearer(token:refresh:)`, `.basic(user:password:)` or
  `.header(name:value:)`. After a 401 the token is refreshed once for all
  waiting requests, then each request is repeated once.
- **Bodies.** `.json(value)`, `.form(["a": "1"])`, `.multipart([...])` and
  `.data(bytes, contentType:)` set their own Content-Type.
- **Headers.** `Accept-Language` from the user's languages, `Accept-Encoding`
  for gzip, `Accept: application/json` for typed calls, then
  `$0.headers`, then per-call `headers:`.
- **JSON.** ISO 8601 dates, with or without fractional seconds.
- **HTTP/2.** HTTPS asks for HTTP/2 in the TLS handshake (ALPN) and falls back
  to HTTP/1.1. `$0.httpVersion = .http1` always uses HTTP/1.1. Plain `http://`
  uses HTTP/1.1.

Hooks and tests:

```swift
let api = Gabriel(baseURL: url) {
    $0.onRequest = { request in request.setValue(sign(request), forHeader: "X-Signature") }
    $0.onResponse = { request, result in print(request.method, request.url, result.status) }
}

// no network in unit tests
let stub = Gabriel(baseURL: url) {
    $0.transport = { request in Gabriel.Response(status: 200, body: Data(#"{"id":1}"#.utf8)) }
}
```

Low level, for full control: `client.data(for: Gabriel.Request(...))` and
`client.stream(for:)`, or the C API:

```c
gab_client *client = gab_client_create(NULL);
gab_request request = gab_request_make("GET", "https://example.com");
gab_callbacks callbacks = {.context = ctx, .on_data = on_data, .on_complete = on_complete};
gab_task task = gab_client_start(client, &request, &callbacks);
```

## Performance

- One network thread per client drives every transfer through the libcurl
  multi interface: connections, DNS answers and TLS sessions are reused
  across requests (tested: a new connection resumes the TLS session).
- Responses are decompressed by libcurl; the body buffer is allocated once
  from `Content-Length`.
- HTTP/2 when the server offers it: parallel requests to one host share one
  connection (up to 100 streams), so there are fewer TCP and TLS handshakes.
- HTTP/3 with `.http3`: QUIC is tried first and TCP joins the race after
  100-200 ms, so a network that blocks UDP still works.
- Over HTTP/1.1, up to 6 connections per host in parallel (`maxConnectionsPerHost`).

Measured against URLSession on a phone and in the simulator: [Benchmarks](Benchmarks/README.md).

## Tests

Tests run against an in-process HTTP/HTTPS server (`Tests/GabrielTestSupport`)
with a test CA in `Tests/CGabrielTests/Fixtures`, grouped like Alamofire's and
AsyncHTTPClient's suites: requests, responses, redirects, streaming, errors and
timeouts, cancellation and lifetimes, concurrency and connection reuse, TLS,
HTTP/2 and HTTP/3. Over TLS the server can also speak HTTP/2 (nghttp2, ALPN "h2"),
and HTTP/3 over QUIC on the same port number (ngtcp2 and nghttp3).

## License

MIT, see [LICENSE](LICENSE). curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 keep their own licenses: see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for their versions and full texts. Each
release zip also carries its library's license as `<Name>.xcframework/LICENSE`.

Banner: mosaic ceiling of the Mausoleum of Galla Placidia, Ravenna, 5th century;
photo by Petar Milošević, [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/),
via [Wikimedia Commons](https://commons.wikimedia.org/wiki/File:Mausoleum_of_Galla_Placidia_ceiling_mosaics.jpg);
cropped, darkened on the left and titled; the banner is CC BY-SA 4.0 as well.
