import Foundation
import GabrielNet
import Testing

// The examples from Sources/GabrielNet/Gabriel.docc, compiled and run against
// stubs, so the documentation cannot drift from the API. Keep them in sync.

private struct User: Codable, Equatable {
    var id: Int
    var name: String
}

private struct NewUser: Encodable { var name: String }
private struct APIProblem: Decodable { var message: String }

private actor Session {
    var accessToken = "old"
    var refreshes = 0
    func refresh() { refreshes += 1; accessToken = "new" }
}

private func json(_ text: String, status: Int = 200) -> Gabriel.Response {
    Gabriel.Response(status: status, body: Data(text.utf8))
}

@Suite struct DocExampleTests {
    let url = URL(string: "https://api.example.com/v1")!

    @Test func overviewAndGettingStarted() async throws {
        let seen = Recorder()
        let api = Gabriel(baseURL: url) {
            $0.headers = ["X-App-Version": "1.4"]
            $0.timeout = 30
            $0.transport = { request in
                seen.add(request)
                return json(#"[{"id":42,"name":"Anna"}]"#)
            }
        }
        let found: [User] = try await api.get("users", query: ["q": "anna", "page": 2])
        #expect(found == [User(id: 42, name: "Anna")])
        #expect(seen.requests.last?.url.absoluteString == "https://api.example.com/v1/users?q=anna&page=2")
        #expect(seen.requests.last?.value(forHeader: "X-App-Version") == "1.4")
        #expect(seen.requests.last?.timeout == 30)

        try await api.post("users", body: .json(NewUser(name: "Anna")))
        try await api.post("login", body: .form(["user": "anna", "password": "secret"]))
        try await api.post("photos", body: .multipart([
            .text("title", "Cat"),
            .init(name: "photo", data: Data([1]), filename: "cat.jpg", contentType: "image/jpeg"),
        ]))
        try await api.put("avatar", body: .data(Data([2]), contentType: "image/png"))
        try await api.send("PROPFIND", "files")
        #expect(seen.requests.map(\.method.rawValue).suffix(5) == ["POST", "POST", "POST", "PUT", "PROPFIND"])
    }

    @Test func snakeCase() async throws {
        struct Profile: Codable, Equatable { var fullName: String }
        let api = Gabriel(baseURL: url) {
            $0.decoder.keyDecodingStrategy = .convertFromSnakeCase
            $0.encoder.keyEncodingStrategy = .convertToSnakeCase
            $0.transport = { request in Gabriel.Response(body: request.body ?? Data()) }
        }
        #expect(try await api.post("echo", body: .json(Profile(fullName: "Bo"))).text == #"{"full_name":"Bo"}"#)
        let back: Profile = try await api.post("echo", body: .json(Profile(fullName: "Bo")))
        #expect(back == Profile(fullName: "Bo"))
    }

    @Test func http2() {
        let api = Gabriel(baseURL: url) {
            $0.httpVersion = .http1
        }
        #expect(api.configuration.httpVersion == .http1)
        #expect(Gabriel(baseURL: url).configuration.httpVersion == .automatic)
    }

    @Test func http3() async throws {
        let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
            $0.httpVersion = .http3
            $0.transport = { _ in json(#"{"id":42,"name":"Anna"}"#) }
        }
        let user: User = try await api.get("users/42")
        #expect(user.id == 42)
        #expect(api.configuration.httpVersion == .http3)
    }

    @Test func errorsAndRetries() async throws {
        let api = Gabriel(baseURL: url) {
            $0.retry = .none
            $0.transport = { request in
                request.url.path.hasSuffix("42") ? json("", status: 404) : json(#"{"message":"bad email"}"#, status: 422)
            }
        }
        var shown: [String] = []
        for path in ["users/42", "users/7"] {
            do {
                let _: User = try await api.get(path)
            } catch let error as Gabriel.Error where error.status == 404 {
                shown.append("not found")
            } catch let error as Gabriel.Error where error.kind == .http {
                let problem = try? error.decode(APIProblem.self)
                shown.append(problem?.message ?? "\(error)")
            }
        }
        #expect(shown == ["not found", "bad email"])
        #expect(Gabriel.Retry(limit: 4, baseDelay: 0.5).limit == 4)
    }

    @Test func uploads() async throws {
        let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
            $0.transport = { request in
                #expect(request.bodyFile?.lastPathComponent == "clip.mp4")
                #expect(request.value(forHeader: "Content-Type") == "video/mp4")
                return Gabriel.Response()
            }
        }
        let video = FileManager.default.temporaryDirectory.appendingPathComponent("clip.mp4")
        try Data("clip".utf8).write(to: video)   // the article's file
        defer { try? FileManager.default.removeItem(at: video) }
        try await api.upload("videos", body: .file(video, contentType: "video/mp4")) { sent, total in
            print("\(sent * 100 / max(total, 1))%")
        }
    }

    @Test func certificateTrust() {
        let api = Gabriel(baseURL: url) {
            $0.pinnedPublicKey = "sha256//<current key hash>;sha256//<next key hash>"
        }
        #expect(api.configuration.caFile == nil)
        let stagingURL = url
        let staging = Gabriel(baseURL: stagingURL) {
            $0.caFile = Bundle.main.path(forResource: "staging-ca", ofType: "pem")
        }
        #expect(staging.configuration.pinnedPublicKey == nil)
    }

    @Test func signingIn() async throws {
        let session = Session()
        let api = Gabriel(baseURL: url) {
            $0.auth = .bearer(
                token: { await session.accessToken },
                refresh: { await session.refresh() }
            )
            $0.transport = { request in
                request.value(forHeader: "Authorization") == "Bearer new" ? json("{}") : json("", status: 401)
            }
        }
        try await api.get("me")
        #expect(await session.refreshes == 1)
    }

    @Test func testingArticle() async throws {
        let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
            $0.transport = { request in
                switch request.url.path {
                case "/users/42": Gabriel.Response(body: Data(#"{"id":42,"name":"Anna"}"#.utf8))
                default: Gabriel.Response(status: 404)
                }
            }
        }
        let user: User = try await api.get("users/42")
        #expect(user == User(id: 42, name: "Anna"))

        let offline = Gabriel(baseURL: url) {
            $0.retry = .none
            $0.transport = { _ in throw Gabriel.Error(.timeout, "offline") }
        }
        await #expect { try await offline.get("x") } throws: { "\($0)" == "timeout: offline" }
    }

    @Test func webSockets() async throws {
        let server = Server()   // the article's server, here the test server's /ws echo
        let session = Session()
        let api = Gabriel(baseURL: server.url("/")) {
            $0.auth = .bearer(token: { await session.accessToken })
            $0.webSocketPingInterval = 30
        }

        let socket = try await api.webSocket("ws")
        try await socket.send("hello")
        try await socket.send(Data([0x01, 0x02]))

        var printed: [String] = []
        for try await message in socket.messages {
            switch message {
            case .text(let text): printed.append("text: \(text)")
            case .data(let data): printed.append("\(data.count) bytes")
            }
            if printed.count == 2 { await socket.close() }   // the article closes elsewhere
        }
        #expect(printed == ["text: hello", "2 bytes"])
        #expect(socket.closeCode == 1000 && socket.closeReason == "")

        let other = try await api.webSocket("ws")
        try await other.close(code: 4000, reason: "logged out")
        #expect(other.closeCode == 4000)
    }

    @Test func serverSentEvents() async throws {
        let seen = Recorder()
        let api = Gabriel(baseURL: url) {
            $0.transport = { request in
                seen.add(request)
                if request.value(forHeader: "Last-Event-ID") == nil {
                    return Gabriel.Response(headers: ["Content-Type": "text/event-stream"],
                                            body: Data("event: goal\nid: 1\ndata: 1-0\n\ndata: half time\nid: 2\n\nretry: 10\n\n".utf8))
                }
                throw CancellationError()   // the second round of the article's loop ends the test
            }
        }

        var printed: [String] = []
        for try await event in try await api.events("live/scores") {
            switch event.type {
            case "goal": printed.append("Goal: \(event.data)")
            default: printed.append(event.data)
            }
        }
        #expect(printed == ["Goal: 1-0", "half time"])

        var lastID: String?
        var wait = Duration.seconds(3)
        while !Task.isCancelled {
            let headers = lastID.map { ["Last-Event-ID": $0] } ?? [:]
            do {
                let events = try await api.events("live/scores", headers: headers)
                defer { lastID = events.lastEventID; wait = events.retry ?? wait }
                for try await event in events {
                    printed.append(event.data)
                }
            } catch is CancellationError {
                break
            } catch {
                printed.append("Stream failed: \(error)")
            }
            try await Task.sleep(for: wait)
        }
        #expect(lastID == "2")
        #expect(wait == .milliseconds(10))
        #expect(printed == ["Goal: 1-0", "half time", "1-0", "half time"])
        #expect(seen.requests.last?.value(forHeader: "Last-Event-ID") == "2")
    }
}
