import GabrielNet
import Foundation
import Testing

struct Person: Codable, Equatable {
    var id: Int
    var fullName: String
    var createdAt: Date
}

actor TokenStore {
    var token: String
    var refreshes = 0
    init(_ token: String) { self.token = token }
    func refresh(to new: String) async {
        refreshes += 1
        try? await Task.sleep(for: .milliseconds(50))
        token = new
    }
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Gabriel.Request] = []
    func add(_ r: Gabriel.Request) { lock.withLock { items.append(r) } }
    var requests: [Gabriel.Request] { lock.withLock { items } }
}

@Suite struct VerbTests {
    let server = Server()

    @Test func getDecodesSnakeCaseJSONWithDates() async throws {
        let api = Gabriel(baseURL: server.url("/")) { $0.decoder.keyDecodingStrategy = .convertFromSnakeCase }
        let person: Person = try await api.get("json")
        #expect(person == Person(id: 42, fullName: "Anna", createdAt: Date(timeIntervalSince1970: 1_796_464_800)))
    }

    @Test func baseURLKeepsItsPathAndQueryIsEncodedInOrder() async throws {
        let api = Gabriel(baseURL: server.url("/target/v1"))
        let r = try await api.get("/users", query: ["q": "a b+c&d", "page": 2, "ids": [1, 2], "skip": nil])
        #expect(r.text == "/target/v1/users?q=a%20b%2Bc%26d&page=2&ids=1&ids=2")
    }

    @Test func absoluteURLIgnoresBaseURL() async throws {
        let api = Gabriel(baseURL: URL(string: "http://example.invalid/v1")!)
        #expect(try await api.get(server.url("/get").absoluteString).text == "GET /get")
    }

    @Test func verbsUseTheirMethods() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        #expect(try await api.get("method").text == "GET")
        #expect(try await api.post("method").text == "POST")
        #expect(try await api.put("method").text == "PUT")
        #expect(try await api.patch("method").text == "PATCH")
        #expect(try await api.delete("method").text == "DELETE")
        #expect(try await api.send("propfind", "method").text == "PROPFIND")
    }

    @Test func jsonBodyRoundTrips() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let sent = Person(id: 1, fullName: "Bo", createdAt: Date(timeIntervalSince1970: 0))
        let back: Person = try await api.post("echo", body: .json(sent))
        #expect(back == sent)
        let raw = try await api.post("echo", body: .json(sent))
        #expect(raw.value(forHeader: "Content-Type") == "application/json")
        #expect(raw.text.contains("\"createdAt\":\"1970-01-01T00:00:00Z\""))
    }

    @Test func formBodyIsURLEncoded() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let r = try await api.post("echo", body: .form(["name": "Anna Lee", "tag": ["a", "b"]]))
        #expect(r.text == "name=Anna%20Lee&tag=a&tag=b")
        #expect(r.value(forHeader: "Content-Type") == "application/x-www-form-urlencoded")
    }

    @Test func multipartBodyHasEveryPart() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let r = try await api.post("echo", body: .multipart([
            .text("title", "Cat"),
            .init(name: "photo", data: Data([1, 2, 3]), filename: "cat.jpg", contentType: "image/jpeg"),
        ]))
        let type = try #require(r.value(forHeader: "Content-Type"))
        let boundary = try #require(type.components(separatedBy: "boundary=").last)
        #expect(type.hasPrefix("multipart/form-data; boundary="))
        let expected = "--\(boundary)\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nCat\r\n"
            + "--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"cat.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n"
        var body = Data(expected.utf8)
        body.append(contentsOf: [1, 2, 3])
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        #expect(r.body == body)
    }

    @Test func multipartNamesCannotAddHeaderLines() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let r = try await api.post("echo", body: .multipart([
            .init(name: "a\"\rX-A: 1", data: Data("v".utf8), filename: "f\nContent-Type: text/html\r\n", contentType: "text/plain"),
        ]))
        let lines = r.text.components(separatedBy: "\r\n")
        #expect(lines.contains("Content-Disposition: form-data; name=\"a%22%0DX-A: 1\"; filename=\"f%0AContent-Type: text/html%0D%0A\""),
                "\(r.text)")
        #expect(!r.text.contains("Content-Type: text/html\r"))
    }

    @Test func multipartNamesPercentEncodeOtherControlCharacters() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let r = try await api.post("echo", body: .multipart([.init(name: "a\0b\tc\u{7F}", data: Data("v".utf8), filename: "\u{1B}é")]))
        #expect(r.text.contains("name=\"a%00b%09c%7F\"; filename=\"%1Bé\""), "\(r.text)")
    }

    @Test(arguments: ["text/plain\r\nX-Injected: yes", "text/plain\n", "text/plain\0"])
    func multipartContentTypeWithControlCharactersIsRefused(type: String) async throws {
        let api = Gabriel(baseURL: server.url("/"))
        await #expect { _ = try await api.post("echo", body: .multipart([.init(name: "a", data: Data(), contentType: type)])) } throws: {
            ($0 as? Gabriel.Error)?.kind == .invalidArgument
        }
    }

    @Test func errorStatusThrowsWithTheBody() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        do {
            try await api.get("status/404")
            Issue.record("expected Gabriel.Error")
        } catch let error as Gabriel.Error {
            #expect(error.status == 404)
            #expect(error.response?.text == "status 404")
            #expect(error.description == "HTTP 404: status 404")
        }
    }

    @Test func headersLayerDefaultsBodyAndCall() async throws {
        let api = Gabriel(baseURL: server.url("/")) {
            $0.headers = ["X-App": "1.0", "X-Mode": "default"]
        }
        let lines = try await api.get("headers", headers: ["x-mode": "call"]).text
        #expect(lines.contains("X-App: 1.0"))
        #expect(lines.contains("x-mode: call"))
        #expect(!lines.contains("default"))
        #expect(lines.contains("Accept-Language: "))
        #expect(lines.contains("Accept-Encoding: "))
    }

    @Test func typedCallsAskForJSON() async throws {
        struct Lines: Decodable {}
        let api = Gabriel(baseURL: server.url("/"))
        let recorder = Recorder()
        let stubbed = Gabriel(baseURL: server.url("/")) {
            $0.transport = { request in recorder.add(request); return Gabriel.Response(body: Data("{}".utf8)) }
        }
        let _: Lines = try await stubbed.get("anything")
        #expect(recorder.requests.first?.value(forHeader: "Accept") == "application/json")
        #expect(!(try await api.get("headers").text.contains("application/json")))
    }

    @Test func hooksSeeAndChangeRequests() async throws {
        let seen = Recorder()
        let api = Gabriel(baseURL: server.url("/")) {
            $0.onRequest = { $0.setValue("signed", forHeader: "X-Signature") }
            $0.onResponse = { request, _ in seen.add(request) }
        }
        #expect(try await api.get("headers").text.contains("X-Signature: signed"))
        #expect(seen.requests.count == 1)
    }

    @Test func downloadWritesTheFileAndReportsProgress() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gabriel-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: file) }
        let last = Recorder()
        let response = try await api.download("bytes/300000", to: file) { received, total in
            if received == total { last.add(Gabriel.Request(url: URL(string: "http://done")!)) }
        }
        #expect(response.status == 200)
        #expect(try Data(contentsOf: file) == pattern(300_000))
        #expect(last.requests.count == 1)
    }

    @Test func failedDownloadThrowsAndLeavesNoFile() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gabriel-\(UUID().uuidString).bin")
        await #expect(throws: Gabriel.Error.self) { try await api.download("status/500", to: file) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

@Suite struct RetryTests {
    let server = Server()
    func api(_ retry: Gabriel.Retry = Gabriel.Retry(baseDelay: 0.01)) -> Gabriel {
        Gabriel(baseURL: server.url("/")) { $0.retry = retry }
    }

    @Test func idempotentRequestsRetryServerErrors() async throws {
        #expect(try await api().get("flaky/1/2").text == "attempt 3")
    }

    @Test func retriesStopAtTheLimit() async throws {
        await #expect { try await api().get("flaky/2/5") } throws: { ($0 as? Gabriel.Error)?.response?.text == "attempt 3" }
    }

    @Test func postIsNotRetriedWithoutAnIdempotencyKey() async throws {
        await #expect { try await api().post("flaky/3/1") } throws: { ($0 as? Gabriel.Error)?.status == 503 }
        #expect(try await api().post("flaky/4/1", headers: ["Idempotency-Key": "k1"]).text == "attempt 2")
    }

    @Test func retryAfterIsHonoured() async throws {
        let start = Date()
        #expect(try await api().get("retry-after/5/1").text == "ok")
        #expect(Date().timeIntervalSince(start) >= 0.9)
    }

    @Test func tooLongRetryAfterIsReturnedAsAnError() async throws {
        let client = api(Gabriel.Retry(baseDelay: 0.01, maxRetryAfter: 0.5))
        await #expect { try await client.get("retry-after/6/5") } throws: { ($0 as? Gabriel.Error)?.status == 429 }
    }

    @Test func noRetriesWithNone() async throws {
        await #expect { try await api(.none).get("flaky/7/1") } throws: { ($0 as? Gabriel.Error)?.status == 503 }
    }

    @Test func connectionFailuresAreRetried() async throws {
        let recorder = Recorder()
        let client = Gabriel(baseURL: server.url("/")) {
            $0.retry = Gabriel.Retry(baseDelay: 0.01)
            $0.transport = { request in
                recorder.add(request)
                if recorder.requests.count < 3 { throw Gabriel.Error(.connect, "refused") }
                return Gabriel.Response(body: Data("ok".utf8))
            }
        }
        #expect(try await client.get("x").text == "ok")
        #expect(recorder.requests.count == 3)
    }
}

@Suite struct AuthTests {
    let server = Server()

    @Test func bearerTokenIsSent() async throws {
        let store = TokenStore("good")
        let api = Gabriel(baseURL: server.url("/")) { $0.auth = .bearer(token: { await store.token }) }
        #expect(try await api.get("auth/good").text == "ok")
    }

    @Test func expiredTokenIsRefreshedOnceForConcurrentRequests() async throws {
        let store = TokenStore("old")
        let api = Gabriel(baseURL: server.url("/")) {
            $0.auth = .bearer(token: { await store.token }, refresh: { await store.refresh(to: "good") })
        }
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { try await api.get("auth/good").text } }
            for try await text in group { #expect(text == "ok") }
        }
        #expect(await store.refreshes == 1)
    }

    @Test func failedRefreshDoesNotLoop() async throws {
        let store = TokenStore("old")
        let api = Gabriel(baseURL: server.url("/")) {
            $0.auth = .bearer(token: { await store.token }, refresh: { await store.refresh(to: "still-wrong") })
        }
        await #expect { try await api.get("auth/good") } throws: { ($0 as? Gabriel.Error)?.status == 401 }
        #expect(await store.refreshes == 1)
    }

    @Test func basicAndHeaderAuth() async throws {
        let basic = Gabriel(baseURL: server.url("/")) { $0.auth = .basic(user: "u", password: "p") }
        #expect(try await basic.get("headers").text.contains("Authorization: Basic dTpw"))
        let key = Gabriel(baseURL: server.url("/")) { $0.auth = .header(name: "X-API-Key", value: "k") }
        #expect(try await key.get("headers").text.contains("X-API-Key: k"))
    }

    @Test func authStaysWithTheOriginOnARedirect() async throws {
        let other = Server()
        let key = Gabriel(baseURL: server.url("/")) {
            $0.auth = .header(name: "X-API-Key", value: "k")
            $0.headers = ["Accept-Language": "fr"]
        }
        let same = try await key.get(server.url("/redirect-to?\(server.url("/headers"))").absoluteString)
        #expect(same.text.contains("X-API-Key: k"))
        let away = try await key.get(server.url("/redirect-to?\(other.url("/headers"))").absoluteString)
        #expect(away.url == other.url("/headers"))
        #expect(away.text.contains("Accept-Language: fr"))
        #expect(!away.text.contains("X-API-Key"))
    }
}

@Suite struct StubTests {
    @Test func stubTransportServesWithoutANetwork() async throws {
        let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
            $0.transport = { request in
                #expect(request.url.absoluteString == "https://api.example.com/v1/people/1")
                return Gabriel.Response(body: Data(#"{"id":1,"fullName":"Bo","createdAt":"2026-12-05T10:00:00.250Z"}"#.utf8))
            }
        }
        let person: Person = try await api.get("people/1")
        #expect(person.createdAt == Date(timeIntervalSince1970: 1_796_464_800.25))
    }

    @Test func linkHeaderGivesTheNextPage() {
        let r = Gabriel.Response(headers: ["Link": #"<https://x.io/a?page=2>; rel="next", <https://x.io/a?page=9>; rel="last""#])
        #expect(r.link(rel: "next") == URL(string: "https://x.io/a?page=2"))
        #expect(r.link(rel: "last") == URL(string: "https://x.io/a?page=9"))
        #expect(r.link(rel: "prev") == nil)
    }

    @Test func serverErrorBodyDecodes() async throws {
        struct APIError: Decodable { var message: String }
        let api = Gabriel { $0.transport = { _ in Gabriel.Response(status: 422, body: Data(#"{"message":"bad email"}"#.utf8)) } }
        do {
            try await api.post("https://x.io/users")
        } catch let error as Gabriel.Error {
            #expect(try error.decode(APIError.self).message == "bad email")
        }
    }
}
func pattern(_ n: Int) -> Data { Data((0..<n).map { UInt8(($0 * 31) % 251) }) }

@Suite struct DecodingErrorTests {
    let server = Server()
    struct Wrong: Decodable { var id: Int; var owner: Owner }
    struct Owner: Decodable { var name: String }

    @Test func aBodyOfTheWrongShapeIsADecodingErrorWithTheResponse() async throws {
        let api = Gabriel(baseURL: server.url("/"))
        do {
            let _: Wrong = try await api.get("json")
            Issue.record("decoded")
        } catch let error as Gabriel.Error {
            #expect(error.kind == .decoding)
            #expect(error.status == 200)
            #expect(error.response?.text.contains("\"full_name\"") == true)
            #expect(error.message.contains("owner: key not found"), "\(error.message)")
            #expect("\(error)".hasPrefix("decoding: Wrong: owner: key not found"), "\(error)")
        }
    }

    @Test func nestedTypeMismatchNamesTheKeyPath() async throws {
        let api = Gabriel(baseURL: URL(string: "https://api.example.com")!) {
            $0.transport = { _ in Gabriel.Response(body: Data(#"{"id":1,"owner":{"name":7}}"#.utf8)) }
        }
        await #expect { let _: Wrong = try await api.get("x") } throws: {
            let error = $0 as? Gabriel.Error
            return error?.kind == .decoding && error?.message.contains("owner.name: expected String") == true
        }
    }
}
