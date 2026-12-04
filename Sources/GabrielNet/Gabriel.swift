import CGabriel
import Foundation

/// HTTP client: a C core over libcurl and OpenSSL with async/await on top.
/// Thread safe; one instance per API is enough.
///
///     let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!)
///     let user: User = try await api.get("users/42")
public final class Gabriel: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Prefix for relative paths: "https://api.example.com/v1".
        public var baseURL: URL?
        /// Sent with every request; per-call headers win.
        public var headers: [String: String] = [:]
        public var auth: Auth?
        public var retry = Retry()
        /// Whole request, seconds; 0 means no limit.
        public var timeout: TimeInterval = 60
        public var decoder: JSONDecoder = .gabriel
        public var encoder: JSONEncoder = .gabriel
        /// Last chance to change a request, after auth: signing, logging.
        public var onRequest: (@Sendable (inout Request) async throws -> Void)?
        /// Sees every response, including ones that will be retried.
        public var onResponse: (@Sendable (Request, Response) -> Void)?
        /// nil sends over the network; set a closure to stub responses in tests.
        public var transport: Transport?

        public var userAgent: String?
        /// PEM bundle that replaces the system trust store.
        public var caFile: String?
        /// "sha256//<base64>"; multiple pins separated by ";".
        public var pinnedPublicKey: String?
        public var connectTimeout: TimeInterval = 15
        public var maxConnectionsPerHost = 6

        public init() {}
    }

    public let configuration: Configuration
    private let raw: OpaquePointer
    let refreshes = SingleFlight()
    let acceptLanguage = preferredLanguagesHeader()

    /// "Gabriel/0.1.0 libcurl/x.y.z OpenSSL/x.y.z ..."
    public static var version: String { String(cString: gab_version()) }

    /// `Gabriel(baseURL: url) { $0.auth = .bearer(token: { token }) }`
    public convenience init(baseURL: URL? = nil, configure: (inout Configuration) -> Void = { _ in }) {
        var configuration = Configuration()
        configuration.baseURL = baseURL
        configure(&configuration)
        self.init(configuration: configuration)
    }

    public init(configuration: Configuration) {
        self.configuration = configuration
        var config = gab_config_default()
        config.connect_timeout = configuration.connectTimeout
        config.max_connections_per_host = UInt32(max(1, configuration.maxConnectionsPerHost))
        // the C client copies the strings
        raw = withOptionalCString(configuration.userAgent) { agent in
            withOptionalCString(configuration.caFile) { ca in
                withOptionalCString(configuration.pinnedPublicKey) { pin in
                    config.user_agent = agent
                    config.ca_file = ca
                    config.pinned_public_key = pin
                    return gab_client_create(&config)
                }
            }
        }
    }

    deinit { gab_client_destroy(raw) }

    /// Low level: sends the request as is and collects the whole body. No base
    /// URL, auth, retries or status check; error statuses are returned.
    public func data(for request: Request) async throws -> Response {
        try Task.checkCancellation()
        let call = Call(client: raw, streaming: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                call.resultContinuation = continuation
                call.start(request)
            }
        } onCancel: {
            call.cancel()
        }
    }

    /// Low level: returns once the response head arrives (with an empty body);
    /// the body follows as a stream. Leaving the stream early cancels the transfer.
    public func stream(for request: Request) async throws -> (Response, AsyncThrowingStream<Data, Swift.Error>) {
        try Task.checkCancellation()
        let (body, bodyContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let call = Call(client: raw, streaming: bodyContinuation)
        bodyContinuation.onTermination = { _ in call.cancel() }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                call.responseContinuation = continuation
                call.start(request)
            }
        } onCancel: {
            call.cancel()
        }
        return (response, body)
    }
}

// MARK: - Request, response, error

extension Gabriel {
    public struct Header: Sendable, Equatable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public struct Request: Sendable {
        public var method: Method
        public var url: URL
        public var headers: [Header] = []
        public var body: Data?
        /// Whole transfer, seconds; 0 means no limit.
        public var timeout: TimeInterval = 60
        /// 0 returns redirects instead of following them.
        public var maxRedirects: Int = 10

        public init(method: Method = .get, url: URL, body: Data? = nil) {
            self.method = method
            self.url = url
            self.body = body
        }

        public func value(forHeader name: String) -> String? {
            headers.last { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }

        /// Replaces every header with this name; nil removes it.
        public mutating func setValue(_ value: String?, forHeader name: String) {
            headers.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if let value { headers.append(Header(name: name, value: value)) }
        }
    }

    public struct Response: Sendable {
        public var status: Int
        public var headers: [Header]
        public var body: Data
        /// Effective URL after redirects.
        public var url: URL?
        /// 10, 11, 20 or 30.
        public var httpVersion: Int
        public var metrics: Metrics

        /// A response made by hand, for stub transports.
        public init(status: Int = 200, headers: [String: String] = [:], body: Data = Data(), url: URL? = nil) {
            self.init(status: status, headers: headers.map { Header(name: $0.key, value: $0.value) }, body: body,
                      url: url, httpVersion: 11, metrics: .zero)
        }

        init(status: Int, headers: [Header], body: Data, url: URL?, httpVersion: Int, metrics: Metrics) {
            self.status = status
            self.headers = headers
            self.body = body
            self.url = url
            self.httpVersion = httpVersion
            self.metrics = metrics
        }

        public var isSuccess: Bool { (200..<300).contains(status) }
        public var text: String { String(decoding: body, as: UTF8.self) }

        public func value(forHeader name: String) -> String? { values(forHeader: name).first }

        public func values(forHeader name: String) -> [String] {
            headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
        }

        public func decode<T: Decodable>(_ type: T.Type = T.self, using decoder: JSONDecoder = .gabriel) throws -> T {
            try decoder.decode(type, from: body)
        }

        /// URL of a `Link` header entry: `link(rel: "next")` for pagination.
        public func link(rel: String) -> URL? {
            for value in values(forHeader: "Link") {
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

    public struct Metrics: Sendable {
        public var nameLookup: TimeInterval
        public var connect: TimeInterval
        public var tlsHandshake: TimeInterval
        public var firstByte: TimeInterval
        public var total: TimeInterval
        public var bytesSent: UInt64
        public var bytesReceived: UInt64
        public var redirects: Int
        public var reusedConnection: Bool

        static let zero = Metrics(nameLookup: 0, connect: 0, tlsHandshake: 0, firstByte: 0, total: 0,
                                  bytesSent: 0, bytesReceived: 0, redirects: 0, reusedConnection: false)
    }

    /// Everything that can go wrong, in one type. `.http` carries the response
    /// of a status outside 200..<300; the rest are transport failures.
    /// Cancellation is reported as CancellationError.
    public struct Error: Swift.Error, Sendable, CustomStringConvertible {
        public enum Kind: Sendable, Equatable {
            case http, timeout, resolve, connect, tls, tooManyRedirects, send, receive, protocolError, invalidArgument, `internal`
        }

        public var kind: Kind
        public var message: String
        public var response: Response?
        public var status: Int? { response?.status }

        public init(_ kind: Kind, _ message: String = "", response: Response? = nil) {
            self.kind = kind
            self.message = message
            self.response = response
        }

        /// Decodes the server's error body: `try error.decode(APIError.self)`.
        public func decode<T: Decodable>(_ type: T.Type, using decoder: JSONDecoder = .gabriel) throws -> T {
            try decoder.decode(type, from: response?.body ?? Data())
        }

        public var description: String {
            if let response, kind == .http { return "HTTP \(response.status): \(response.text.prefix(200))" }
            return message.isEmpty ? "\(kind)" : "\(kind): \(message)"
        }

        /// Worth another try: the connection, not the request, failed.
        var isTransient: Bool { [.timeout, .connect, .send, .receive].contains(kind) }
    }
}

// MARK: - Bridge to the C client

/// State of one request, shared between the caller and the network thread.
private final class Call: @unchecked Sendable {
    private let lock = NSLock()
    private let client: OpaquePointer
    private let streaming: AsyncThrowingStream<Data, Swift.Error>.Continuation?
    private var task: gab_task = 0
    private var cancelled = false
    private var finished = false
    private var response: Gabriel.Response?
    private var body = Data()
    var resultContinuation: CheckedContinuation<Gabriel.Response, Swift.Error>?
    var responseContinuation: CheckedContinuation<Gabriel.Response, Swift.Error>?

    init(client: OpaquePointer, streaming: AsyncThrowingStream<Data, Swift.Error>.Continuation?) {
        self.client = client
        self.streaming = streaming
    }

    func start(_ request: Gabriel.Request) {
        let context = Unmanaged.passRetained(self).toOpaque()   // released in on_complete
        var callbacks = gab_callbacks(context: context, on_response: callOnResponse, on_data: callOnData,
                                      on_complete: callOnComplete)
        let names = request.headers.map { strdup($0.name)! }, values = request.headers.map { strdup($0.value)! }
        defer { (names + values).forEach { free($0) } }
        var headers = zip(names, values).map { gab_header(name: $0, value: $1) }

        let id: gab_task = request.method.rawValue.withCString { method in
            request.url.absoluteString.withCString { url in
                headers.withUnsafeMutableBufferPointer { h in
                    var r = gab_request_make(method, url)
                    r.headers = UnsafePointer(h.baseAddress)
                    r.header_count = h.count
                    r.timeout = request.timeout
                    r.max_redirects = UInt32(max(0, request.maxRedirects))
                    guard let body = request.body else { return gab_client_start(client, &r, &callbacks) }
                    return body.withUnsafeBytes { b in
                        r.body = b.baseAddress ?? UnsafeRawPointer(bitPattern: 1)
                        r.body_length = b.count
                        return gab_client_start(client, &r, &callbacks)
                    }
                }
            }
        }
        if id == 0 {
            Unmanaged<Call>.fromOpaque(context).release()
            complete(.failure(Gabriel.Error(.invalidArgument, "invalid request")))
            return
        }
        let cancelNow = lock.withLock {
            task = id
            return cancelled
        }
        if cancelNow { gab_client_cancel(client, id) }
    }

    func cancel() {
        let id: gab_task = lock.withLock {
            cancelled = true
            return finished ? 0 : task
        }
        if id != 0 { gab_client_cancel(client, id) }
    }

    fileprivate func didReceive(_ r: Gabriel.Response) {
        let pending = lock.withLock {
            response = r
            if streaming == nil, let length = r.value(forHeader: "Content-Length").flatMap(Int.init) {
                body.reserveCapacity(min(length, 64 << 20))   // one allocation for the whole body
            }
            defer { responseContinuation = nil }
            return responseContinuation
        }
        pending?.resume(returning: r)
    }

    fileprivate func didReceive(_ data: Data) {
        if let streaming {
            streaming.yield(data)
        } else {
            lock.withLock { body.append(data) }
        }
    }

    fileprivate func complete(_ outcome: Result<Gabriel.Metrics, Swift.Error>) {
        let (result, head, response, body) = lock.withLock {
            finished = true
            defer {
                resultContinuation = nil
                responseContinuation = nil
            }
            return (resultContinuation, responseContinuation, self.response, self.body)
        }
        switch outcome {
        case .success(let metrics):
            if var response {
                response.body = body
                response.metrics = metrics
                result?.resume(returning: response)
            } else {
                result?.resume(throwing: Gabriel.Error(.protocolError, "no response"))
            }
            head?.resume(throwing: Gabriel.Error(.protocolError, "no response"))
            streaming?.finish()
        case .failure(let error):
            result?.resume(throwing: error)
            head?.resume(throwing: error)
            streaming?.finish(throwing: error)
        }
    }
}

private func call(_ context: UnsafeMutableRawPointer?) -> Call {
    Unmanaged<Call>.fromOpaque(context!).takeUnretainedValue()
}

private func callOnResponse(_ context: UnsafeMutableRawPointer?, _ response: UnsafePointer<gab_response>?) {
    let r = response!.pointee
    let headers = (0..<r.header_count).map {
        Gabriel.Header(name: String(cString: r.headers[$0].name), value: String(cString: r.headers[$0].value))
    }
    call(context).didReceive(Gabriel.Response(status: Int(r.status), headers: headers, body: Data(),
                                              url: URL(string: String(cString: r.url)),
                                              httpVersion: Int(r.http_version), metrics: .zero))
}

private func callOnData(_ context: UnsafeMutableRawPointer?, _ data: UnsafeRawPointer?, _ length: Int) {
    call(context).didReceive(Data(bytes: data!, count: length))
}

private func callOnComplete(_ context: UnsafeMutableRawPointer?, _ error: gab_error, _ message: UnsafePointer<CChar>?,
                            _ metrics: UnsafePointer<gab_metrics>?) {
    let c = Unmanaged<Call>.fromOpaque(context!).takeRetainedValue()
    let m = metrics!.pointee
    switch error {
    case GAB_OK:
        c.complete(.success(Gabriel.Metrics(nameLookup: m.name_lookup, connect: m.connect, tlsHandshake: m.tls_handshake,
                                            firstByte: m.first_byte, total: m.total, bytesSent: m.bytes_sent,
                                            bytesReceived: m.bytes_received, redirects: Int(m.redirects),
                                            reusedConnection: m.reused_connection)))
    case GAB_ERR_CANCELLED:
        c.complete(.failure(CancellationError()))
    default:
        c.complete(.failure(Gabriel.Error(Gabriel.Error.Kind(error), message.map { String(cString: $0) } ?? "")))
    }
}

extension Gabriel.Error.Kind {
    init(_ error: gab_error) {
        switch error {
        case GAB_ERR_INVALID_ARGUMENT: self = .invalidArgument
        case GAB_ERR_TIMEOUT: self = .timeout
        case GAB_ERR_RESOLVE: self = .resolve
        case GAB_ERR_CONNECT: self = .connect
        case GAB_ERR_TLS: self = .tls
        case GAB_ERR_TOO_MANY_REDIRECTS: self = .tooManyRedirects
        case GAB_ERR_SEND: self = .send
        case GAB_ERR_RECEIVE: self = .receive
        case GAB_ERR_PROTOCOL: self = .protocolError
        default: self = .internal
        }
    }
}

private func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let s else { return body(nil) }
    return s.withCString { body($0) }
}
