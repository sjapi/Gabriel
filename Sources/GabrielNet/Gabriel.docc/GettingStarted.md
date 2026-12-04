# Getting Started

Add the package, create a client and make your first requests.

## Add the package

Gabriel links curl, OpenSSL and nghttp2 built from source. Build them once:

```sh
git clone https://github.com/sjapi/Gabriel.git
cd Gabriel
git submodule update --init --depth 1 Vendor/curl Vendor/openssl Vendor/nghttp2
brew install cmake
scripts/build-deps.sh
```

Then add the folder as a local package in Xcode, or in `Package.swift`:

```swift
.package(path: "../Gabriel")
// target dependency:
.product(name: "GabrielNet", package: "Gabriel")
```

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

Without a type you get the ``Gabriel/Response`` itself:

```swift
let page = try await api.get("feed")
print(page.status, page.text, page.value(forHeader: "ETag") ?? "")
let next = page.link(rel: "next")      // pagination through the Link header
```

Methods other than the common five go through `send(_:_:)`,
and any string is a method: `try await api.send("PROPFIND", "files")`.
