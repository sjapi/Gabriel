# Downloads

Save large responses straight to a file.

``Gabriel/download(_:query:headers:to:progress:)`` streams the body to disk
instead of memory and reports progress as bytes arrive:

```swift
let file = FileManager.default.temporaryDirectory.appendingPathComponent("map.zip")
try await api.download("maps/vietnam.zip", to: file) { received, total in
    if let total { print("\(received * 100 / total)%") }
}
```

The file appears only when the download is complete; a failed or cancelled
download leaves nothing behind. Downloads have no overall timeout and are not
retried.

For server-sent events, see <doc:ServerSentEvents>. For other streaming, use
the low-level ``Gabriel/stream(for:)``, which yields the body piece by piece.
