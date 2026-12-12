import Foundation

// High-level API: verbs, base URL, query, bodies, JSON, auth, retries.
//
//     let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!) {
//         $0.auth = .bearer(token: { await store.token }, refresh: { try await store.refresh() })
//     }
//     let user: User = try await api.get("users/42")
//     let made: User = try await api.post("users", body: .json(NewUser(name: "Anna")))
//     try await api.delete("users/42")

extension Gabriel {
    /// HTTP method. Any string literal works too: `"PROPFIND"`.
    public struct Method: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue.uppercased() }
        public init(stringLiteral value: String) { self.init(rawValue: value) }
        public var description: String { rawValue }

        /// GET: read.
        public static let get: Method = "GET"
        /// POST: create or act; not retried without an `Idempotency-Key`.
        public static let post: Method = "POST"
        /// PUT: replace.
        public static let put: Method = "PUT"
        /// PATCH: change part.
        public static let patch: Method = "PATCH"
        /// DELETE: remove.
        public static let delete: Method = "DELETE"
        /// HEAD: like GET, headers only.
        public static let head: Method = "HEAD"

        /// Safe to repeat: retried automatically.
        public var isIdempotent: Bool { ["GET", "HEAD", "PUT", "DELETE", "OPTIONS", "TRACE"].contains(rawValue) }
    }

    /// Query parameters in order. `["q": "anna", "page": 2, "ids": [1, 2], "skip": nil]`
    /// gives `q=anna&page=2&ids=1&ids=2`: arrays repeat the key, nil is dropped.
    public struct Query: ExpressibleByDictionaryLiteral, Sendable {
        /// Name and value pairs in order; a name may repeat.
        public var items: [(name: String, value: String)]

        /// Creates a query from pairs, for repeated keys in a set order.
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
        /// Encoded with the client's encoder; `application/json`.
        case json(any Encodable)
        /// `application/x-www-form-urlencoded`, as HTML forms send.
        case form(Query)
        /// `multipart/form-data`, for file uploads.
        case multipart([Part])
        /// Raw bytes with the given content type.
        case data(Data, contentType: String = "application/octet-stream")
        /// The contents of a file, read from disk while it is sent, so a large video does
        /// not need its size in memory. See ``Gabriel/Request/bodyFile``.
        case file(URL, contentType: String = "application/octet-stream")

        /// One field of a multipart/form-data body.
        public struct Part: Sendable {
            /// Form field name. `"`, CR and LF are sent percent-encoded, as browsers do, and
            /// so are the other control characters (`%00` for NUL).
            public var name: String
            /// Field content.
            public var data: Data
            /// File name shown to the server; makes the part a file. Encoded like ``name``.
            public var filename: String?
            /// Content type; files default to `application/octet-stream`. A control
            /// character other than tab (CR, LF, NUL, ...) fails the request with `.invalidArgument`.
            public var contentType: String?

            /// Creates a field or, with a file name, a file.
            public init(name: String, data: Data, filename: String? = nil, contentType: String? = nil) {
                self.name = name
                self.data = data
                self.filename = filename
                self.contentType = contentType
            }

            /// A plain text field.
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
    public struct Retry: Sendable {
        /// Retries after the first attempt.
        public var limit: Int
        /// Exponential backoff with full jitter: random(0, baseDelay * 2^attempt).
        public var baseDelay: TimeInterval
        /// A longer `Retry-After` is not waited for: the error is returned.
        public var maxRetryAfter: TimeInterval
        /// Statuses worth another try.
        public var statuses: Set<Int> = [408, 429, 500, 502, 503, 504]

        /// Creates a policy; the defaults are what a client starts with.
        public init(limit: Int = 2, baseDelay: TimeInterval = 0.3, maxRetryAfter: TimeInterval = 60) {
            self.limit = limit
            self.baseDelay = baseDelay
            self.maxRetryAfter = maxRetryAfter
        }

        /// Never retry.
        public static let none = Retry(limit: 0)
    }

    /// Sends a request somewhere; the default goes over the network.
    /// Replace it in tests: `$0.transport = { request in Gabriel.Response(body: json) }`.
    public typealias Transport = @Sendable (Request) async throws -> Response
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

extension Gabriel {
    /// GET; returns the response.
    @discardableResult
    public func get(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> Response {
        try await send(.get, path, query: query, headers: headers)
    }

    /// GET; decodes the JSON response.
    public func get<T: Decodable>(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> T {
        try await send(.get, path, query: query, headers: headers)
    }
    /// POST; returns the response.

    @discardableResult
    public func post(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> Response {
        try await send(.post, path, query: query, body: body, headers: headers)
    }

    /// POST; decodes the JSON response.
    public func post<T: Decodable>(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> T {
        try await send(.post, path, query: query, body: body, headers: headers)
    }
    /// PUT; returns the response.

    @discardableResult
    public func put(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> Response {
        try await send(.put, path, query: query, body: body, headers: headers)
    }

    /// PUT; decodes the JSON response.
    public func put<T: Decodable>(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> T {
        try await send(.put, path, query: query, body: body, headers: headers)
    }
    /// PATCH; returns the response.

    @discardableResult
    public func patch(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> Response {
        try await send(.patch, path, query: query, body: body, headers: headers)
    }

    /// PATCH; decodes the JSON response.
    public func patch<T: Decodable>(_ path: String, query: Query = [:], body: Body? = nil, headers: [String: String] = [:]) async throws -> T {
        try await send(.patch, path, query: query, body: body, headers: headers)
    }
    /// DELETE; returns the response.

    @discardableResult
    public func delete(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> Response {
        try await send(.delete, path, query: query, headers: headers)
    }

    /// DELETE; decodes the JSON response.
    public func delete<T: Decodable>(_ path: String, query: Query = [:], headers: [String: String] = [:]) async throws -> T {
        try await send(.delete, path, query: query, headers: headers)
    }

    /// Any method. Throws `Gabriel.Error` (kind `.http`) for statuses outside 200..<300.
    @discardableResult
    public func send(_ method: Method, _ path: String, query: Query = [:], body: Body? = nil,
                     headers: [String: String] = [:]) async throws -> Response {
        try await perform(makeRequest(method, path, query: query, body: body, headers: headers))
    }

    /// Any method, decoding the JSON response. A body that does not decode throws
    /// `Gabriel.Error` of kind `.decoding`, with the response.
    public func send<T: Decodable>(_ method: Method, _ path: String, query: Query = [:], body: Body? = nil,
                                   headers: [String: String] = [:]) async throws -> T {
        var request = try makeRequest(method, path, query: query, body: body, headers: headers)
        if request.value(forHeader: "Accept") == nil { request.setValue("application/json", forHeader: "Accept") }
        let response = try await perform(request)
        do {
            return try response.decode(T.self, using: configuration.decoder)
        } catch let error as DecodingError {
            throw Error(.decoding, "\(T.self): \(describe(error))", response: response)
        }
    }

    /// Sends `body`, by default with POST, and reports progress as its bytes go out. Use
    /// `.file` for a large body: it is read from disk while it is sent. Auth, retries and
    /// the status check work as for the other verbs; a retry or a
    /// redirect that sends the body again starts the progress again from 0. `progress`
    /// runs on the network thread, so keep it short.
    @discardableResult
    public func upload(_ path: String, method: Method = .post, query: Query = [:], body: Body,
                       headers: [String: String] = [:],
                       progress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)? = nil) async throws -> Response {
        try await perform(makeRequest(method, path, query: query, body: body, headers: headers), uploadProgress: progress)
    }

    /// Saves the body to `file` (replacing it) and reports progress as bytes arrive.
    /// Not retried; goes over the network even when a stub transport is set.
    @discardableResult
    public func download(_ path: String, query: Query = [:], headers: [String: String] = [:], to file: URL,
                         progress: (@Sendable (_ received: Int64, _ total: Int64?) -> Void)? = nil) async throws -> Response {
        var request = try makeRequest(.get, path, query: query, body: nil, headers: headers)
        request.timeout = 0
        _ = try await authorize(&request)
        if let onRequest = configuration.onRequest { try await onRequest(&request) }
        var (response, chunks) = try await stream(for: request)
        guard response.isSuccess else {
            for try await chunk in chunks { response.body.append(chunk) }
            throw Error(.http, response: response)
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

extension Gabriel {
    func makeRequest(_ method: Method, _ path: String, query: Query, body: Body?, headers: [String: String]) throws -> Request {
        var target = path
        if let base = configuration.baseURL?.absoluteString, !path.contains("://") {
            // URL(string:relativeTo:) would drop the base path ("/v1"), so join by hand
            let trimmed = path.drop { $0 == "/" }
            target = trimmed.isEmpty ? base : (base.hasSuffix("/") ? base : base + "/") + trimmed
        }
        if !query.items.isEmpty { target += (target.contains("?") ? "&" : "?") + query.encoded }
        guard let url = URL(string: target) else { throw Error(.invalidArgument, "invalid URL: \(target)") }

        var request = Request(method: method, url: url)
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
            request.body = try multipartBody(parts, boundary: boundary)
            request.setValue("multipart/form-data; boundary=\(boundary)", forHeader: "Content-Type")
        case .data(let data, let contentType):
            request.body = data
            request.setValue(contentType, forHeader: "Content-Type")
        case .file(let file, let contentType):
            request.bodyFile = file
            request.setValue(contentType, forHeader: "Content-Type")
        }
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { request.setValue(value, forHeader: name) }
        return request
    }

    /// Auth, hooks, retries and token refresh around the transport.
    func perform(_ original: Request,
                 uploadProgress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> Response {
        let retry = configuration.retry
        var attempt = 0
        var refreshed = false
        while true {
            var request = original
            let sentToken = try await authorize(&request)
            if let onRequest = configuration.onRequest { try await onRequest(&request) }
            let retryable = attempt < retry.limit &&
                (request.method.isIdempotent || request.value(forHeader: "Idempotency-Key") != nil)

            let response: Response
            do {
                response = try await transport(request, uploadProgress: uploadProgress)
            } catch let error as Error where retryable && error.isTransient {
                attempt += 1
                try await Task.sleep(for: .seconds(backoff(attempt)))
                continue
            }
            configuration.onResponse?(request, response)

            if response.status == 401, !refreshed, case .bearer(let token, let refresh?)? = configuration.auth {
                refreshed = true
                // another request may have refreshed already while this one was in flight
                if try await token() == sentToken { try await refreshes.run(refresh) }
                continue
            }
            if retryable, retry.statuses.contains(response.status), let delay = retryDelay(response, attempt: attempt + 1) {
                attempt += 1
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            guard response.isSuccess else { throw Error(.http, response: response) }
            return response
        }
    }

    func transport(_ request: Request,
                   uploadProgress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> Response {
        try validate(request)   // also for a stub, so tests catch what the network refuses
        if let stub = configuration.transport { return try await stub(request) }
        return try await data(for: request, uploadProgress: uploadProgress)
    }

    /// Adds credentials; returns the bearer token used, for the refresh check.
    func authorize(_ request: inout Request) async throws -> String? {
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
    private func retryDelay(_ response: Response, attempt: Int) -> TimeInterval? {
        guard let header = response.value(forHeader: "Retry-After") else { return backoff(attempt) }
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

/// "en-US, ru;q=0.9, de;q=0.8" from the user's preferred languages.
func preferredLanguagesHeader() -> String? {
    let languages = Locale.preferredLanguages.prefix(3)
    guard !languages.isEmpty else { return nil }
    return languages.enumerated().map { i, l in i == 0 ? l : "\(l);q=\(String(format: "%.1f", 1 - Double(i) * 0.1))" }
        .joined(separator: ", ")
}

private func multipartBody(_ parts: [Gabriel.Body.Part], boundary: String) throws -> Data {
    // as the HTML form encoding does (RFC 7578 4.2) for '"', CR and LF: a lone CR or LF would
    // end the header line; other control characters (NUL, ...) are encoded the same way
    func quoted(_ s: String) -> String {
        var out = ""
        for scalar in s.unicodeScalars {
            if scalar == "\"" || scalar.value < 0x20 || scalar.value == 0x7F {
                out += String(format: "%%%02X", scalar.value)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
    var data = Data()
    for part in parts {
        var head = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(quoted(part.name))\""
        if let filename = part.filename { head += "; filename=\"\(quoted(filename))\"" }
        head += "\r\n"
        if let type = part.contentType ?? (part.filename != nil ? "application/octet-stream" : nil) {
            guard isFieldValue(type) else {
                throw Gabriel.Error(.invalidArgument, "multipart content type holds a control character")
            }
            head += "Content-Type: \(type)\r\n"
        }
        data.append(Data((head + "\r\n").utf8))
        data.append(part.data)
        data.append(Data("\r\n".utf8))
    }
    data.append(Data("--\(boundary)--\r\n".utf8))
    return data
}

/// "user.address.city: key not found" from a decoder failure.
private func describe(_ error: DecodingError) -> String {
    func path(_ context: DecodingError.Context, _ key: CodingKey? = nil) -> String {
        let keys = context.codingPath + (key.map { [$0] } ?? [])
        let text = keys.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        return text.isEmpty ? "top level" : String(text.drop { $0 == "." })
    }
    switch error {
    case .keyNotFound(let key, let context): return "\(path(context, key)): key not found"
    case .valueNotFound(let type, let context): return "\(path(context)): expected \(type), found null"
    case .typeMismatch(let type, let context): return "\(path(context)): expected \(type); \(context.debugDescription)"
    case .dataCorrupted(let context): return "\(path(context)): \(context.debugDescription)"
    @unknown default: return "\(error)"
    }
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
