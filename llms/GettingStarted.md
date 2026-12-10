# Getting Started

Add the package, create a client and make your first requests.

## Add the package

In Xcode choose File > Add Package Dependencies and enter
`https://github.com/sjapi/Gabriel`, or add it to `Package.swift`:

```swift
.package(url: "https://github.com/sjapi/Gabriel", .upToNextMinor(from: "0.2.0"))
// target dependency:
.product(name: "GabrielNet", package: "Gabriel")
```

curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 come prebuilt with each release, so there is
nothing to build. While the version is 0.x a breaking change bumps the minor
version, which `.upToNextMinor` keeps out.

## Create a client

A client keeps connections, DNS answers and TLS sessions warm, so create one
per API and keep it:

```swift
import GabrielNet

let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
    $0.headers = ["X-App-Version": "1.4"]
    $0.timeout = 30
}
```

Paths are added to the base URL, including its path: `api.get("users")` asks
for `https://api.example.com/v1/users`. A full URL is used as is.

## HTTP/2

Over HTTPS, Gabriel asks for HTTP/2 during the TLS handshake and uses it when
the server agrees; otherwise it uses HTTP/1.1. Plain `http://` URLs always use
HTTP/1.1. With HTTP/2, parallel requests to one host share one connection.
`Gabriel.Response.httpVersion` tells which version answered: 20 or 11
(30 for HTTP/3).

To always use HTTP/1.1, for example to debug, to work around a server or proxy
with broken HTTP/2, or to compare speed:

```swift
let api = Gabriel(baseURL: url) {
    $0.httpVersion = .http1
}
```

For hosts that serve HTTP/3, `.http3` tries QUIC first and falls back to
HTTP/2; see [HTTP/3](https://sjapi.github.io/Gabriel/llms/HTTP3.md).

## Read JSON

Say what type you expect and the response is decoded:

```swift
struct User: Decodable {
    var id: Int
    var name: String
}

let user: User = try await api.get("users/42")
let found: [User] = try await api.get("users", query: ["q": "anna", "page": 2])
```

Dates in ISO 8601 work out of the box, with or without fractional seconds.
For snake_case APIs, change the decoder once:

```swift
let api = Gabriel(baseURL: url) {
    $0.decoder.keyDecodingStrategy = .convertFromSnakeCase
    $0.encoder.keyEncodingStrategy = .convertToSnakeCase
}
```

## Send data

Pick a body; each kind sets its own `Content-Type`:

```swift
try await api.post("users", body: .json(NewUser(name: "Anna")))
try await api.post("login", body: .form(["user": "anna", "password": secret]))
try await api.post("photos", body: .multipart([
    .text("title", "Cat"),
    .init(name: "photo", data: jpeg, filename: "cat.jpg", contentType: "image/jpeg"),
]))
try await api.put("avatar", body: .data(png, contentType: "image/png"))
```

## Read anything else

Without a type you get the `Gabriel.Response` itself:

```swift
let page = try await api.get("feed")
print(page.status, page.text, page.value(forHeader: "ETag") ?? "")
let next = page.link(rel: "next")      // pagination through the Link header
```

Methods other than the common five go through `send(_:_:)`,
and any string is a method: `try await api.send("PROPFIND", "files")`.
