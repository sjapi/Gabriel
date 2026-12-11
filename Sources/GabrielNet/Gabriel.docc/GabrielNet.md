# ``GabrielNet``

Networking for iOS and macOS: a small C HTTP client over libcurl and OpenSSL, with a Swift API you can learn in a minute.

## Overview

One type, ``Gabriel``, does all the work. Create one per API and share it.

```swift
import GabrielNet

let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!)

let user: User = try await api.get("users/42")
let made: User = try await api.post("users", body: .json(NewUser(name: "Anna")))
try await api.delete("users/42")
```

Every call checks the status, retries what is safe to retry, refreshes expired
tokens and decodes JSON. Everything underneath is open source and built from
source: the C core, libcurl, OpenSSL, nghttp2 (HTTP/2), and ngtcp2 with
nghttp3 (HTTP/3).

## Topics

### Essentials

- <doc:GettingStarted>
- ``Gabriel``

### Requests

- ``Gabriel/Body``
- ``Gabriel/Query``
- ``Gabriel/Method``
- ``Gabriel/Request``

### Responses and Errors

- <doc:ErrorsAndRetries>
- ``Gabriel/Response``
- ``Gabriel/Error``
- ``Gabriel/Retry``

### Authentication

- <doc:SigningIn>
- ``Gabriel/Auth``

### Real-Time Messages

- <doc:WebSockets>
- ``Gabriel/WebSocket``
- <doc:ServerSentEvents>
- ``Gabriel/ServerSentEvent``
- ``Gabriel/EventStream``

### Files and Testing

- <doc:Downloads>
- <doc:Testing>
- ``Gabriel/Transport``

### Platform and Internals

- <doc:CertificateTrust>
- <doc:HTTP3>
- <doc:AppleLimits>
- <doc:CAPI>
- ``Gabriel/HTTPVersion``
