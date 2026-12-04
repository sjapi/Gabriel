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
