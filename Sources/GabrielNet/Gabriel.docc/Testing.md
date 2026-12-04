# Testing

Test code that uses Gabriel without a network.

Set a ``Gabriel/Transport`` to answer requests yourself. Auth, retries, status
checks and JSON decoding still run, so tests cover your real behaviour:

```swift
let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
    $0.transport = { request in
        switch request.url.path {
        case "/users/42": Gabriel.Response(body: Data(#"{"id":42,"name":"Anna"}"#.utf8))
        default: Gabriel.Response(status: 404)
        }
    }
}

let user: User = try await api.get("users/42")
```

Throw ``Gabriel/Error`` from the transport to simulate network failures:

```swift
$0.transport = { _ in throw Gabriel.Error(.timeout, "offline") }
```

To see what your app sends, record requests in ``Gabriel/Configuration/onResponse``,
which also sees responses that are going to be retried.
