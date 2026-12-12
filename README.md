# Gabriel

![Gabriel](.github/social-preview.jpg)

[![CI](https://github.com/sjapi/Gabriel/actions/workflows/ci.yml/badge.svg)](https://github.com/sjapi/Gabriel/actions/workflows/ci.yml)
[![CVE check](https://github.com/sjapi/Gabriel/actions/workflows/cve.yml/badge.svg)](https://github.com/sjapi/Gabriel/actions/workflows/cve.yml)
[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fsjapi%2FGabriel%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/sjapi/Gabriel)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fsjapi%2FGabriel%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/sjapi/Gabriel)

**Networking for iOS and macOS.** Named after the archangel who carried messages.

A small open source HTTP client with a Swift async/await API. Under it are
libcurl, OpenSSL, nghttp2, ngtcp2 and nghttp3, built from pinned sources.

- HTTP/1.1, HTTP/2 and WebSockets, and HTTP/3 (QUIC) when you ask for it
- TLS checked with the system trust store, plus optional certificate pinning
- Retries, token refresh, JSON, multipart, uploads and downloads with progress, server-sent events
- A daily CVE check of every bundled library
- About 3.4 MB in an iOS app (1.6 MB compressed)

Gabriel is in the official [list of libcurl bindings](https://curl.se/libcurl/bindings.html), under Swift.

## Installation

In Xcode: File > Add Package Dependencies, `https://github.com/sjapi/Gabriel`.
In `Package.swift`:

```swift
.package(url: "https://github.com/sjapi/Gabriel", .upToNextMinor(from: "0.3.0")),
.product(name: "GabrielNet", package: "Gabriel"),   // or "CGabriel" for the C API
```

iOS 17+ and macOS 14+. The libraries come prebuilt with each release, so there
is no build step. While the version is 0.x, a breaking change bumps the minor
version: see [CHANGELOG.md](CHANGELOG.md).

## Usage

```swift
import GabrielNet

let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
    $0.auth = .bearer(token: { await store.token }, refresh: { try await store.refresh() })
}

let user: User = try await api.get("users/42")
let made: User = try await api.post("users", body: .json(NewUser(name: "Anna")))
try await api.download("files/big.zip", to: file) { received, total in }

// HTTP/3: QUIC first, HTTP/2 over TCP if UDP is blocked
let fast = Gabriel(baseURL: url) { $0.httpVersion = .http3 }

// no network in unit tests
let stub = Gabriel(baseURL: url) {
    $0.transport = { request in Gabriel.Response(status: 200, body: Data(#"{"id":1}"#.utf8)) }
}
```

A status outside 200..<300 throws `Gabriel.Error`. GET, HEAD, PUT and DELETE are retried up
to 2 times with backoff, and after a 401 the token is refreshed once.
Details: [Errors and retries](https://sjapi.github.io/Gabriel/documentation/gabrielnet/errorsandretries/).

## Documentation

[sjapi.github.io/Gabriel](https://sjapi.github.io/Gabriel/): guides (getting started,
sign-in, errors and retries, downloads, server-sent events, WebSockets, testing,
C API) and the full
Swift and C reference.

For AI agents: [llms.txt](https://sjapi.github.io/Gabriel/llms.txt) or
[llms-full.txt](https://sjapi.github.io/Gabriel/llms-full.txt) (everything in one
file; the module is `GabrielNet`). To work on Gabriel itself, read [AGENTS.md](AGENTS.md).

## Why Gabriel

URLSession is closed source and runs only on Apple platforms. In Gabriel the
whole HTTP and TLS stack is open source and pinned in `deps.lock`. It reports
the time of every phase of a request (DNS, connect, TLS, first byte), and the
C API can be called from any language.
Measured against URLSession: [Benchmarks](Benchmarks/README.md).

## Limits on Apple platforms

Gabriel uses BSD sockets, not Apple's networking stack, so:

- No background transfers: wrap important work in `beginBackgroundTask`
- No system proxy, VPN On Demand or Low Data Mode
- App Transport Security does not apply, Gabriel checks TLS itself
- No old TLS algorithms (TLS 1.0 and 1.1, 3DES, RC4, SM2, GOST and others)

All limits: [Apple platform limits](https://sjapi.github.io/Gabriel/documentation/gabrielnet/applelimits/).

## Working on Gabriel

```sh
git submodule update --init --checkout --depth 1 Vendor/curl Vendor/openssl Vendor/nghttp2 Vendor/ngtcp2 Vendor/nghttp3
brew install cmake
scripts/build-deps.sh      # writes Artifacts/*.xcframework
swift test
```

To update a bundled library: [docs/UPDATING.md](docs/UPDATING.md).
To report a security problem: [SECURITY.md](SECURITY.md).

## License

MIT, see [LICENSE](LICENSE). curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 keep their own licenses: see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for their versions and full texts. Each
release zip also carries its library's license as `<Name>.xcframework/LICENSE`.

Banner: mosaic ceiling of the Mausoleum of Galla Placidia, Ravenna, 5th century;
photo by Petar Milošević, [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/),
via [Wikimedia Commons](https://commons.wikimedia.org/wiki/File:Mausoleum_of_Galla_Placidia_ceiling_mosaics.jpg);
cropped, darkened and set with the Gabriel logo; the banner is CC BY-SA 4.0 as well.
The logo files are in [docs/brand](docs/brand).
