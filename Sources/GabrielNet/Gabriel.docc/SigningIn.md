# Authentication

Bearer tokens with refresh, basic auth and API keys.

## Bearer tokens

Give Gabriel a way to read the current token and, optionally, to refresh it:

```swift
let api = Gabriel(baseURL: url) {
    $0.auth = .bearer(
        token: { await session.accessToken },
        refresh: { try await session.refresh() }   // must store the new token
    )
}
```

When a request gets `401 Unauthorized`:

1. If another request already refreshed the token meanwhile, the request is
   simply repeated with the new one.
2. Otherwise `refresh` runs. Requests that fail at the same moment wait for
   this one refresh instead of starting their own.
3. The request is repeated once. A second 401 is thrown as
   ``Gabriel/Error`` with status 401: log the user out there.

## Basic auth and API keys

```swift
let staging = Gabriel(baseURL: url) { $0.auth = .basic(user: "qa", password: secret) }
let maps = Gabriel(baseURL: url) { $0.auth = .header(name: "X-API-Key", value: key) }
```

A user and password inside the URL (`https://user:password@host`) are not
sent: use `.basic`.

## Signing requests

For anything else, change each request just before it is sent:

```swift
let api = Gabriel(baseURL: url) {
    $0.onRequest = { request in
        request.setValue(sign(request), forHeader: "X-Signature")
    }
}
```
