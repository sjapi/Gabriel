import Foundation

// High-level API: verbs, base URL, query, bodies, JSON, auth, retries.
//
//     let api = HTTPClient(baseURL: URL(string: "https://api.example.com/v1")!) {
//         $0.auth = .bearer(token: { await store.token }, refresh: { try await store.refresh() })
//     }
//     let user: User = try await api.get("users/42")
//     let made: User = try await api.post("users", body: .json(NewUser(name: "Anna")))
//     try await api.delete("users/42")

/// HTTP method. Any string literal works too: `"PROPFIND"`.
public struct HTTPMethod: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue.uppercased() }
    public init(stringLiteral value: String) { self.init(rawValue: value) }
    public var description: String { rawValue }

    public static let get: HTTPMethod = "GET"
    public static let post: HTTPMethod = "POST"
    public static let put: HTTPMethod = "PUT"
    public static let patch: HTTPMethod = "PATCH"
    public static let delete: HTTPMethod = "DELETE"
    public static let head: HTTPMethod = "HEAD"

    /// Safe to repeat: retried automatically.
    public var isIdempotent: Bool { ["GET", "HEAD", "PUT", "DELETE", "OPTIONS", "TRACE"].contains(rawValue) }
}

/// Query parameters in order. `["q": "anna", "page": 2, "ids": [1, 2], "skip": nil]`
/// gives `q=anna&page=2&ids=1&ids=2`: arrays repeat the key, nil is dropped.
public struct Query: ExpressibleByDictionaryLiteral, Sendable {
    public var items: [(name: String, value: String)]

    public init(_ items: [(name: String, value: String)] = []) { self.items = items }

    public init(dictionaryLiteral elements: (String, (any Sendable)?)...) {
        items = elements.flatMap { name, value -> [(name: String, value: String)] in
            switch value {
            case nil: []
            case let list as [Any]: list.map { (name, "\($0)") }
            case let value?: [(name, "\(value)")]
            }
        }
    }

    /// `application/x-www-form-urlencoded` form, also used for URL queries.
    public var encoded: String {
        items.map { "\(percentEncode($0.name))=\(percentEncode($0.value))" }.joined(separator: "&")
    }
}

/// Request body; each kind sets its own Content-Type.
public enum Body {
    case json(any Encodable)
    case form(Query)
    case multipart([Part])
    case data(Data, contentType: String = "application/octet-stream")

    /// One field of a multipart/form-data body.
    public struct Part: Sendable {
        public var name: String
        public var data: Data
        public var filename: String?
        public var contentType: String?

        public init(name: String, data: Data, filename: String? = nil, contentType: String? = nil) {
            self.name = name
            self.data = data
            self.filename = filename
            self.contentType = contentType
        }

        public static func text(_ name: String, _ value: String) -> Part { Part(name: name, data: Data(value.utf8)) }
    }
}

/// Credentials added to every request.
public enum Auth: Sendable {
    /// `Authorization: Bearer <token>`. After a 401, `refresh` runs once for all
    /// waiting requests (it must store the new token so `token` returns it),
    /// then the request is repeated once.
    case bearer(token: @Sendable () async throws -> String, refresh: (@Sendable () async throws -> Void)? = nil)
    /// `Authorization: Basic base64(user:password)`.
    case basic(user: String, password: String)
    /// Any header, for API keys: `.header(name: "X-API-Key", value: key)`.
    case header(name: String, value: String)
}

/// When failed requests are repeated. Only idempotent methods, or requests
/// with an `Idempotency-Key` header, are retried.
public struct RetryPolicy: Sendable {
    /// Retries after the first attempt.
    public var limit: Int
    /// Exponential backoff with full jitter: random(0, baseDelay * 2^attempt).
    public var baseDelay: TimeInterval
    /// A longer `Retry-After` is not waited for: the error is returned.
    public var maxRetryAfter: TimeInterval
    public var statuses: Set<Int> = [408, 429, 500, 502, 503, 504]

    public init(limit: Int = 2, baseDelay: TimeInterval = 0.3, maxRetryAfter: TimeInterval = 60) {
        self.limit = limit
        self.baseDelay = baseDelay
        self.maxRetryAfter = maxRetryAfter
    }

    public static let none = RetryPolicy(limit: 0)
}

/// A response with a status outside 200..<300.
public struct HTTPError: Error, Sendable, CustomStringConvertible {
    public var result: HTTPResult
    public var status: Int { result.status }

    /// Decodes the server's error body: `try error.decode(APIError.self)`.
    public func decode<T: Decodable>(_ type: T.Type, using decoder: JSONDecoder = .gabriel) throws -> T {
        try decoder.decode(type, from: result.body)
    }

    public var description: String { "HTTP \(status): \(result.text.prefix(200))" }
}

/// Sends a request somewhere; the default goes over the network.
/// Replace it in tests: `$0.transport = { request in HTTPResult(status: 200, body: json) }`.
public typealias Transport = @Sendable (HTTPRequest) async throws -> HTTPResult

extension HTTPResult {
    /// A response made by hand, for stub transports.
    public init(status: Int = 200, headers: [String: String] = [:], body: Data = Data(), url: URL? = nil) {
        self.init(response: HTTPResponse(status: status, httpVersion: 11, url: url,
                                         headers: headers.map { HTTPHeader(name: $0.key, value: $0.value) }),
                  body: body, metrics: .zero)
    }

    public var status: Int { response.status }
    public var isSuccess: Bool { (200..<300).contains(status) }
    public var text: String { String(decoding: body, as: UTF8.self) }

    public func decode<T: Decodable>(_ type: T.Type = T.self, using decoder: JSONDecoder = .gabriel) throws -> T {
        try decoder.decode(type, from: body)
    }

    /// URL of a `Link` header entry: `link(rel: "next")` for pagination.
    public func link(rel: String) -> URL? {
        for value in response.values(forHeader: "Link") {
            for entry in value.split(separator: ",") {
                let parts = entry.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                guard let target = parts.first, target.hasPrefix("<"), target.hasSuffix(">") else { continue }
                let rels = parts.dropFirst().filter { $0.hasPrefix("rel=") }
                    .flatMap { $0.dropFirst(4).trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: " ") }
                if rels.contains(where: { $0 == rel }) { return URL(string: String(target.dropFirst().dropLast())) }
            }
        }
        return nil
    }
}

extension HTTPMetrics {
    static let zero = HTTPMetrics(nameLookup: 0, connect: 0, tlsHandshake: 0, firstByte: 0, total: 0,
                                  bytesSent: 0, bytesReceived: 0, redirects: 0, reusedConnection: false)
}

extension HTTPRequest {
    public func value(forHeader name: String) -> String? {
        headers.last { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Replaces every header with this name; nil removes it.
    public mutating func setValue(_ value: String?, forHeader name: String) {
        headers.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if let value { headers.append(HTTPHeader(name: name, value: value)) }
    }
}

extension JSONDecoder {
    /// ISO 8601 dates with or without fractional seconds; keys as written.
    /// For snake_case APIs set `keyDecodingStrategy = .convertFromSnakeCase`.
    public static var gabriel: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date(text, strategy: .iso8601) { return date }
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not an ISO 8601 date: \(text)")
        }
        return decoder
    }
}

extension JSONEncoder {
    /// ISO 8601 dates; keys as written.
    public static var gabriel: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

// MARK: - Verbs

extension HTTPClient {
    @discardableResult
    public func get(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> HTTPResult {
        try await send(.get, path, query: query, headers: headers)
    }

    public func get<T: Decodable>(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> T {
        try await send(.get, path, query: query, headers: headers)
    }

    @discardableResult
    public func post(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> HTTPResult {
        try await send(.post, path, query: query, body: body, headers: headers)
    }

    public func post<T: Decodable>(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> T {
        try await send(.post, path, query: query, body: body, headers: headers)
    }

    @discardableResult
    public func put(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> HTTPResult {
        try await send(.put, path, query: query, body: body, headers: headers)
    }

    public func put<T: Decodable>(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> T {
        try await send(.put, path, query: query, body: body, headers: headers)
    }

    @discardableResult
    public func patch(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> HTTPResult {
        try await send(.patch, path, query: query, body: body, headers: headers)
    }

    public func patch<T: Decodable>(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> T {
        try await send(.patch, path, query: query, body: body, headers: headers)
    }

    @discardableResult
    public func delete(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> HTTPResult {
        try await send(.delete, path, query: query, headers: headers)
    }

    public func delete<T: Decodable>(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> T {
        try await send(.delete, path, query: query, headers: headers)
    }

    /// Any method. Throws `HTTPError` for statuses outside 200..<300.
    @discardableResult
    public func send(_ method: HTTPMethod, _ path: String, query: Query = [:], body: Body? = nil,
                     headers: [String: String] = [:]) async throws -> HTTPResult {
        try await perform(makeRequest(method, path, query: query, body: body, headers: headers))
    }

    /// Any method, decoding the JSON response.
    public func send<T: Decodable>(_ method: HTTPMethod, _ path: String, query: Query = [:], body: Body? = nil,
                                   headers: [String: String] = [:]) async throws -> T {
        var request = try makeRequest(method, path, query: query, body: body, headers: headers)
        if request.value(forHeader: "Accept") == nil { request.setValue("application/json", forHeader: "Accept") }
        return try await perform(request).decode(T.self, using: configuration.decoder)
    }

    /// Saves the body to `file` (replacing it) and reports progress as bytes arrive.
    /// Not retried; goes over the network even when a stub transport is set.
    @discardableResult
    public func download(_ path: String, query: Query = [:], headers: [String: String] = [:], to file: URL,
                         progress: (@Sendable (_ received: Int64, _ total: Int64?) -> Void)? = nil) async throws -> HTTPResponse {
        var request = try makeRequest(.get, path, query: query, body: nil, headers: headers)
        request.timeout = 0
        _ = try await authorize(&request)
        if let onRequest = configuration.onRequest { try await onRequest(&request) }
        let (response, chunks) = try await stream(for: request)
        guard (200..<300).contains(response.status) else {
            var body = Data()
            for try await chunk in chunks { body.append(chunk) }
            throw HTTPError(result: HTTPResult(response: response, body: body, metrics: .zero))
        }
        let total = response.value(forHeader: "Content-Length").flatMap(Int64.init)
        let partial = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString)")
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partial)
        do {
            var received: Int64 = 0
            progress?(0, total)
            for try await chunk in chunks {
                try handle.write(contentsOf: chunk)
                received += Int64(chunk.count)
                progress?(received, total)
            }
            try handle.close()
            _ = try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: partial, to: file)
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        return response
    }
}

// MARK: - Building and performing requests

extension HTTPClient {
    func makeRequest(_ method: HTTPMethod, _ path: String, query: Query, body: Body?,
                     headers: [String: String]) throws -> HTTPRequest {
        var target = path
        if let base = configuration.baseURL?.absoluteString, !path.contains("://") {
            // URL(string:relativeTo:) would drop the base path ("/v1"), so join by hand
            let trimmed = path.drop { $0 == "/" }
            target = trimmed.isEmpty ? base : (base.hasSuffix("/") ? base : base + "/") + trimmed
        }
        if !query.items.isEmpty { target += (target.contains("?") ? "&" : "?") + query.encoded }
        guard let url = URL(string: target) else {
            throw NetworkError(code: .invalidArgument, message: "invalid URL: \(target)")
        }

        var request = HTTPRequest(method: method, url: url)
        request.timeout = configuration.timeout
        if let languages = acceptLanguage { request.setValue(languages, forHeader: "Accept-Language") }
        for (name, value) in configuration.headers.sorted(by: { $0.key < $1.key }) { request.setValue(value, forHeader: name) }
        switch body {
        case nil: break
        case .json(let value):
            request.body = try configuration.encoder.encode(value)
            request.setValue("application/json", forHeader: "Content-Type")
        case .form(let fields):
            request.body = Data(fields.encoded.utf8)
            request.setValue("application/x-www-form-urlencoded", forHeader: "Content-Type")
        case .multipart(let parts):
            let boundary = "gabriel-\(UUID().uuidString)"
            request.body = multipartBody(parts, boundary: boundary)
            request.setValue("multipart/form-data; boundary=\(boundary)", forHeader: "Content-Type")
        case .data(let data, let contentType):
            request.body = data
            request.setValue(contentType, forHeader: "Content-Type")
        }
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { request.setValue(value, forHeader: name) }
        return request
    }

    /// Auth, hooks, retries and token refresh around the transport.
    func perform(_ original: HTTPRequest) async throws -> HTTPResult {
        let retry = configuration.retry
        var attempt = 0
        var refreshed = false
        while true {
            var request = original
            let sentToken = try await authorize(&request)
            if let onRequest = configuration.onRequest { try await onRequest(&request) }
            let retryable = attempt < retry.limit &&
                (request.method.isIdempotent || request.value(forHeader: "Idempotency-Key") != nil)

            let result: HTTPResult
            do {
                result = try await transport(request)
            } catch let error as NetworkError where retryable && error.code.isTransient {
                attempt += 1
                try await Task.sleep(for: .seconds(backoff(attempt)))
                continue
            }
            configuration.onResponse?(request, result)

            if result.status == 401, !refreshed, case .bearer(let token, let refresh?)? = configuration.auth {
                refreshed = true
                // another request may have refreshed already while this one was in flight
                if try await token() == sentToken { try await refreshes.run(refresh) }
                continue
            }
            if retryable, retry.statuses.contains(result.status), let delay = retryDelay(result, attempt: attempt + 1) {
                attempt += 1
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            guard result.isSuccess else { throw HTTPError(result: result) }
            return result
        }
    }

    func transport(_ request: HTTPRequest) async throws -> HTTPResult {
        if let stub = configuration.transport { return try await stub(request) }
        return try await data(for: request)
    }

    /// Adds credentials; returns the bearer token used, for the refresh check.
    func authorize(_ request: inout HTTPRequest) async throws -> String? {
        switch configuration.auth {
        case nil:
            return nil
        case .bearer(let token, _)?:
            let value = try await token()
            request.setValue("Bearer \(value)", forHeader: "Authorization")
            return value
        case .basic(let user, let password)?:
            request.setValue("Basic \(Data("\(user):\(password)".utf8).base64EncodedString())", forHeader: "Authorization")
            return nil
        case .header(let name, let value)?:
            request.setValue(value, forHeader: name)
            return nil
        }
    }

    private func backoff(_ attempt: Int) -> TimeInterval {
        Double.random(in: 0...(configuration.retry.baseDelay * pow(2, Double(attempt - 1))))
    }

    /// Seconds to wait before the next attempt, or nil to give up.
    private func retryDelay(_ result: HTTPResult, attempt: Int) -> TimeInterval? {
        guard let header = result.response.value(forHeader: "Retry-After") else { return backoff(attempt) }
        let seconds = TimeInterval(header.trimmingCharacters(in: .whitespaces))
            ?? httpDate(header)?.timeIntervalSinceNow
            ?? backoff(attempt)
        let wait = max(0, seconds)
        return wait <= configuration.retry.maxRetryAfter ? wait : nil
    }
}

/// Runs one refresh at a time; callers arriving meanwhile wait for the same one.
actor SingleFlight {
    private var running: Task<Void, Error>?

    func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
        if let running { return try await running.value }
        let task = Task { try await work() }
        running = task
        defer { running = nil }
        try await task.value
    }
}

extension NetworkError.Code {
    /// Worth another try: the connection, not the request, failed.
    var isTransient: Bool { [.timeout, .connect, .send, .receive].contains(self) }
}

/// "en-US, ru;q=0.9, de;q=0.8" from the user's preferred languages.
func preferredLanguagesHeader() -> String? {
    let languages = Locale.preferredLanguages.prefix(3)
    guard !languages.isEmpty else { return nil }
    return languages.enumerated().map { i, l in i == 0 ? l : "\(l);q=\(String(format: "%.1f", 1 - Double(i) * 0.1))" }
        .joined(separator: ", ")
}

private func multipartBody(_ parts: [Body.Part], boundary: String) -> Data {
    func quoted(_ s: String) -> String { s.replacingOccurrences(of: "\"", with: "%22").replacingOccurrences(of: "\r\n", with: " ") }
    var data = Data()
    for part in parts {
        var head = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(quoted(part.name))\""
        if let filename = part.filename { head += "; filename=\"\(quoted(filename))\"" }
        head += "\r\n"
        if let type = part.contentType ?? (part.filename != nil ? "application/octet-stream" : nil) {
            head += "Content-Type: \(type)\r\n"
        }
        data.append(Data((head + "\r\n").utf8))
        data.append(part.data)
        data.append(Data("\r\n".utf8))
    }
    data.append(Data("--\(boundary)--\r\n".utf8))
    return data
}

private let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

private func percentEncode(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
}

/// "Sun, 06 Nov 1994 08:49:37 GMT" (RFC 9110 IMF-fixdate).
private func httpDate(_ text: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: text)
}
