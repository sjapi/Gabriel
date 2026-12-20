# Downloads and Uploads

Save large responses straight to a file, and send a file without loading it into memory.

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

## Uploads

``Gabriel/upload(_:method:query:body:headers:progress:)`` sends a body, by default
with POST, and reports progress as its bytes go out. With `.file`, the file is
read from disk in pieces while it is sent, so a 500 MB video does not need
500 MB of memory:

```swift
let video = URL(fileURLWithPath: "/path/to/clip.mp4")
try await api.upload("videos", body: .file(video, contentType: "video/mp4")) { sent, total in
    print("\(sent * 100 / max(total, 1))%")
}
```

`.file` works with every verb, also without progress:
`try await api.put("avatar", body: .file(photo, contentType: "image/jpeg"))`.
The file must be local and must not change while it is sent. It is read on the
client's network thread, so a file in iCloud Drive that is not downloaded yet
throws `.invalidArgument`: download it first. Uploads have the client's timeout,
and are retried like other requests: only with an idempotent method, such as
PUT, or an `Idempotency-Key` header. A retry, or a redirect that sends the body
again, starts the progress again from 0. The progress closure runs on the
network thread, so keep it short. Low level: ``Gabriel/Request/bodyFile`` and
``Gabriel/data(for:uploadProgress:)``.

For server-sent events, see <doc:ServerSentEvents>. For other streaming, use
the low-level ``Gabriel/stream(for:)``, which yields the body piece by piece.
