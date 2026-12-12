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

## Redirects

Credentials in headers stay with the server you named. When a response
redirects to another origin (another scheme, host or port), the next request
sends only these of the headers you set: `Accept`, `Accept-Language`,
`Content-Language`, `Range`, `If-Range`, `If-None-Match`, `If-Modified-Since`,
`If-Match`, `If-Unmodified-Since`, `Last-Event-ID`, `Cache-Control`, and
`Content-Type` and `Content-Encoding` while it still has a body.
`Authorization`, cookies, API keys and every other header are left out. They
stay left out for the rest of the redirects, even when one leads back to the
first origin. Redirects within the same origin keep every header.

A change of scheme is another origin too: a redirect from `http://api.example.com`
to `https://api.example.com` drops `X-API-Key`. Use an `https` base URL from the
start. A request to an `https` URL never follows a redirect to `http`.

The body is not a header: a 307 or 308 redirect sends the same body again, also
to another origin, as browsers do. Do not put a secret in a body you send to a
server that may redirect it elsewhere. To handle a redirect yourself, set
``Gabriel/Request/maxRedirects`` to 0 and read the `Location` header.

## Signing requests

For anything else, change each request just before it is sent:

```swift
let api = Gabriel(baseURL: url) {
    $0.onRequest = { request in
        request.setValue(sign(request), forHeader: "X-Signature")
    }
}
```
