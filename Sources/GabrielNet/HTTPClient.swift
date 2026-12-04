import CGabriel
import Foundation

public struct HTTPHeader: Sendable, Equatable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct HTTPRequest: Sendable {
    public var method: HTTPMethod
    public var url: URL
    public var headers: [HTTPHeader] = []
    public var body: Data?
    /// Whole transfer, seconds; 0 means no limit.
    public var timeout: TimeInterval = 60
    /// 0 returns redirects instead of following them.
    public var maxRedirects: Int = 10

    public init(method: HTTPMethod = .get, url: URL, body: Data? = nil) {
        self.method = method
        self.url = url
        self.body = body
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    /// 10, 11, 20 or 30.
    public var httpVersion: Int
    /// Effective URL after redirects.
    public var url: URL?
    public var headers: [HTTPHeader]

    public func value(forHeader name: String) -> String? { values(forHeader: name).first }

    public func values(forHeader name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }
}

public struct HTTPMetrics: Sendable {
    public var nameLookup: TimeInterval
    public var connect: TimeInterval
    public var tlsHandshake: TimeInterval
    public var firstByte: TimeInterval
    public var total: TimeInterval
    public var bytesSent: UInt64
    public var bytesReceived: UInt64
    public var redirects: Int
    public var reusedConnection: Bool
}

public struct HTTPResult: Sendable {
    public var response: HTTPResponse
    public var body: Data
    public var metrics: HTTPMetrics
}

/// Transport failure. HTTP error statuses are responses, not errors;
/// cancellation is reported as CancellationError.
public struct NetworkError: Error, Sendable, Equatable {
    public enum Code: Sendable, Equatable {
        case invalidArgument, timeout, resolve, connect, tls, tooManyRedirects, send, receive, protocolError, `internal`
    }

    public var code: Code
    public var message: String

    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }
}

/// An HTTP client backed by Gabriel (libcurl + OpenSSL). Thread safe.
public final class HTTPClient: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var userAgent: String?
        /// PEM bundle that replaces the system trust store.
        public var caFile: String?
        /// "sha256//<base64>"; multiple pins separated by ";".
        public var pinnedPublicKey: String?
        public var connectTimeout: TimeInterval = 15
        public var maxConnectionsPerHost = 6

        /// Prefix for relative paths: "https://api.example.com/v1".
        public var baseURL: URL?
        /// Sent with every request; per-call headers win.
        public var headers: [String: String] = [:]
        public var auth: Auth?
        public var retry = RetryPolicy()
        /// Whole request, seconds; 0 means no limit.
        public var timeout: TimeInterval = 60
        public var decoder: JSONDecoder = .gabriel
        public var encoder: JSONEncoder = .gabriel
        /// Last chance to change a request, after auth: signing, logging.
        public var onRequest: (@Sendable (inout HTTPRequest) async throws -> Void)?
        /// Sees every response, including ones that will be retried.
        public var onResponse: (@Sendable (HTTPRequest, HTTPResult) -> Void)?
        /// nil sends over the network; set a closure to stub responses in tests.
        public var transport: Transport?

        public init(userAgent: String? = nil, caFile: String? = nil, pinnedPublicKey: String? = nil) {
            self.userAgent = userAgent
            self.caFile = caFile
            self.pinnedPublicKey = pinnedPublicKey
        }
    }

    private let raw: OpaquePointer
    public let configuration: Configuration
    let refreshes = SingleFlight()
    let acceptLanguage = preferredLanguagesHeader()

    public static var version: String { String(cString: gab_version()) }

    /// `HTTPClient(baseURL: url) { $0.auth = ...; $0.headers["X-App"] = "1.0" }`
    public convenience init(baseURL: URL? = nil, configure: (inout Configuration) -> Void = { _ in }) {
        var configuration = Configuration()
        configuration.baseURL = baseURL
        configure(&configuration)
        self.init(configuration: configuration)
    }

    public init(configuration: Configuration = Configuration()) {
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

    /// Performs the request and collects the whole body.
    public func data(for request: HTTPRequest) async throws -> HTTPResult {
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

    /// Returns once the response head arrives; the body follows as a stream.
    /// Leaving the stream early cancels the transfer.
    public func stream(for request: HTTPRequest) async throws -> (HTTPResponse, AsyncThrowingStream<Data, Error>) {
        try Task.checkCancellation()
        let (body, bodyContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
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

/// State of one request, shared between the caller and the network thread.
private final class Call: @unchecked Sendable {
    private let lock = NSLock()
    private let client: OpaquePointer
    private let streaming: AsyncThrowingStream<Data, Error>.Continuation?
    private var task: gab_task = 0
    private var cancelled = false
    private var finished = false
    private var response: HTTPResponse?
    private var body = Data()
    var resultContinuation: CheckedContinuation<HTTPResult, Error>?
    var responseContinuation: CheckedContinuation<HTTPResponse, Error>?

    init(client: OpaquePointer, streaming: AsyncThrowingStream<Data, Error>.Continuation?) {
        self.client = client
        self.streaming = streaming
    }

    func start(_ request: HTTPRequest) {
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
            complete(.failure(NetworkError(code: .invalidArgument, message: "invalid request")))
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

    fileprivate func didReceive(_ r: HTTPResponse) {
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

    fileprivate func complete(_ outcome: Result<HTTPMetrics, Error>) {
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
            if let response { result?.resume(returning: HTTPResult(response: response, body: body, metrics: metrics)) }
            else { result?.resume(throwing: NetworkError(code: .protocolError, message: "no response")) }
            head?.resume(throwing: NetworkError(code: .protocolError, message: "no response"))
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
        HTTPHeader(name: String(cString: r.headers[$0].name), value: String(cString: r.headers[$0].value))
    }
    call(context).didReceive(HTTPResponse(status: Int(r.status), httpVersion: Int(r.http_version),
                                          url: URL(string: String(cString: r.url)), headers: headers))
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
        c.complete(.success(HTTPMetrics(nameLookup: m.name_lookup, connect: m.connect, tlsHandshake: m.tls_handshake,
                                        firstByte: m.first_byte, total: m.total, bytesSent: m.bytes_sent,
                                        bytesReceived: m.bytes_received, redirects: Int(m.redirects),
                                        reusedConnection: m.reused_connection)))
    case GAB_ERR_CANCELLED:
        c.complete(.failure(CancellationError()))
    default:
        c.complete(.failure(NetworkError(code: NetworkError.Code(error),
                                         message: message.map { String(cString: $0) } ?? "")))
    }
}

extension NetworkError.Code {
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
