# CMobNet

A small, fully open-source HTTP client for iOS and macOS: a C API on top of
libcurl and OpenSSL built from source, plus a thin Swift async/await layer.

```
CMobNetKit (Swift)   HTTPClient.data(for:) / stream(for:)
CMobNet (C)          cmobnet.h — one network thread, libcurl multi interface
CCurl, COpenSSL     xcframeworks built from Vendor/curl and Vendor/openssl
```

TLS certificates are verified with the system trust store (Apple SecTrust)
unless a CA file is configured. Certificate pinning is supported.

## Why

URLSession is closed source and works only on Apple platforms. CMobNet is
transparent instead: the whole HTTP and TLS stack is open source, pinned in
`deps.lock` and built from source. The C API stays the same on any platform
and can be called from any language. It reports timing for every phase of a
request (DNS, connect, TLS, first byte, total) and supports public-key pinning.

## Limitations on Apple platforms

CMobNet talks to the network through BSD sockets, not through Apple's
networking stack, so it gets none of the system's networking policy:

- **Background.** iOS suspends an app soon after it leaves the foreground, and
  then its sockets stop. There are no background transfers like URLSession's
  background sessions, which a system daemon runs. Wrap work that must finish
  in `beginBackgroundTask` (about 30 seconds).
- **Cellular and VPN On Demand.** BSD sockets do not turn on the cellular radio
  or start a VPN On Demand connection by themselves.
- **Proxies.** The system proxy and PAC settings are not read.
- **Low Data Mode.** Constrained and expensive networks are not taken into
  account (URLSession's `allowsConstrainedNetworkAccess` has no counterpart).
- **App Transport Security** does not apply. TLS is checked by CMobNet itself:
  the system trust store through SecTrust, or a CA file, plus optional pinning.
- **HTTP/2** is not built in yet (`USE_NGHTTP2=OFF`): requests use HTTP/1.1.
- **App size.** curl and OpenSSL are linked statically. The static archives are
  about 11 MB before linking; check the size of your release build.
- **Export compliance.** The App Store asks about encryption. Standard HTTPS
  usually qualifies for the exemption.

## Setup

```sh
git submodule update --init --depth 1 Vendor/curl Vendor/openssl
brew install cmake
scripts/build-deps.sh      # writes Artifacts/*.xcframework
```

## Updating curl and OpenSSL

```sh
scripts/update-deps.sh     # pins both submodules to the latest GitHub release tags, writes deps.lock
scripts/build-deps.sh      # rebuilds the xcframeworks
swift test                 # host tests (set CMOBNET_OFFLINE=1 to skip the live TLS test)
xcodebuild test -scheme CMobNet-Package -destination 'platform=iOS Simulator,name=iPhone 17'
git add Vendor deps.lock && git commit
```

## Usage

```swift
let client = HTTPClient()
let result = try await client.data(for: HTTPRequest(url: URL(string: "https://example.com")!))
print(result.response.status, result.body.count, result.metrics.total)
```

```c
cn_client *client = cn_client_create(NULL);
cn_request request = cn_request_make("GET", "https://example.com");
cn_callbacks callbacks = {.context = ctx, .on_data = on_data, .on_complete = on_complete};
cn_task task = cn_client_start(client, &request, &callbacks);
```

## Tests

Tests run against an in-process HTTP/HTTPS server (`Tests/CMobNetTestSupport`)
with a test CA in `Tests/CMobNetTests/Fixtures`, grouped like Alamofire's and
AsyncHTTPClient's suites: requests, responses, redirects, streaming, errors and
timeouts, cancellation and lifetimes, concurrency and connection reuse, TLS.

## License

MIT, see [LICENSE](LICENSE). curl and OpenSSL keep their own licenses (Vendor/curl/COPYING, Vendor/openssl/LICENSE.txt).
