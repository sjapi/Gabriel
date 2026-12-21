import CGabriel
import Foundation

/// HTTP client: a C core over libcurl and OpenSSL with async/await on top.
/// Thread safe; one instance per API is enough.
///
///     let api = Gabriel(baseURL: URL(string: "https://api.example.com/v1")!)
///     let user: User = try await api.get("users/42")
public final class Gabriel: @unchecked Sendable {
    /// Settings of a client, fixed when it is created.
    public struct Configuration: Sendable {
        /// Prefix for relative paths: "https://api.example.com/v1".
        public var baseURL: URL?
        /// Sent with every request; per-call headers win.
        public var headers: [String: String] = [:]
        /// Credentials added to every request; nil sends none.
        public var auth: Auth?
        /// When failed requests are repeated; `.none` turns retries off.
        public var retry = Retry()
        /// Whole request, seconds; 0 means no limit.
        public var timeout: TimeInterval = 60
        /// Decodes typed responses: ISO 8601 dates, keys as written.
        public var decoder: JSONDecoder = .gabriel
        /// Encodes `.json` bodies: ISO 8601 dates, keys as written.
        public var encoder: JSONEncoder = .gabriel
        /// Last chance to change a request, after auth: signing, logging.
        public var onRequest: (@Sendable (inout Request) async throws -> Void)?
        /// Sees every response, including ones that will be retried.
        public var onResponse: (@Sendable (Request, Response) -> Void)?
        /// nil sends over the network; set a closure to stub responses in tests.
        public var transport: Transport?

        /// `User-Agent` header; nil sends "Gabriel/<version>". A control character other
        /// than tab (CR, LF, NUL, ...) makes every request throw `.invalidArgument`, also
        /// one sent to a stub ``transport``.
        public var userAgent: String?
        /// PEM bundle that replaces the system trust store.
        public var caFile: String?
        /// "sha256//<base64>"; multiple pins separated by ";".
        public var pinnedPublicKey: String?
        /// Seconds to set up a connection, including TLS.
        public var connectTimeout: TimeInterval = 15
        /// Parallel connections to one host; more requests wait in line.
        /// Over HTTP/2 and HTTP/3, parallel requests share one connection.
        public var maxConnectionsPerHost = 6
        /// HTTP/2 when the server offers it, `.http3` to try HTTP/3 first, or
        /// `.http1` to always use HTTP/1.1.
        public var httpVersion: HTTPVersion = .automatic
        /// Seconds between PINGs on each WebSocket; 0 sends none. A socket fails
        /// with a `.timeout` error when no PONG arrives before the next PING is due.
        public var webSocketPingInterval: TimeInterval = 0

        /// Defaults for everything; change fields afterwards.
        public init() {}
    }

    /// Which HTTP version a client asks for.
    public enum HTTPVersion: Sendable, Equatable {
        /// HTTP/2 over HTTPS when the server offers it, otherwise HTTP/1.1.
        /// Plain `http://` URLs use HTTP/1.1.
        case automatic
        /// Always HTTP/1.1: for debugging, servers or proxies with broken
        /// HTTP/2, and benchmarks.
        case http1
        /// HTTP/3 over QUIC (UDP) for HTTPS, with `.automatic` over TCP as the
        /// fallback: TCP starts when QUIC fails or gets no answer within 100 ms,
        /// and the first connection to finish its handshake wins. Plain
        /// `http://` URLs use HTTP/1.1. See <doc:HTTP3>.
        ///
        /// Needs the `CNgtcp2` and `CNghttp3` libraries, in the release zips
        /// since 0.2.0. Without them (0.1.0), `.http3` quietly works like
        /// `.automatic`.
        case http3
    }

    /// The settings this client was created with.
    public let configuration: Configuration
    /// The C client; nil when the user agent is invalid (see `validate(_:webSocket:)`).
    let raw: OpaquePointer?
    private let network: NetworkWatch?
    let refreshes = SingleFlight()
    let acceptLanguage = preferredLanguagesHeader()

    /// "Gabriel/0.4.0 libcurl/x.y.z OpenSSL/x.y.z ..."
    public static var version: String { String(cString: gab_version()) }

    /// `Gabriel(baseURL: url) { $0.auth = .bearer(token: { token }) }`
    public convenience init(baseURL: URL? = nil, configure: (inout Configuration) -> Void = { _ in }) {
        var configuration = Configuration()
        configuration.baseURL = baseURL
        configure(&configuration)
        self.init(configuration: configuration)
    }

    /// Creates a client from complete settings.
    public init(configuration: Configuration) {
        self.configuration = configuration
        var config = gab_config_default()
        config.connect_timeout = configuration.connectTimeout
        config.max_connections_per_host = UInt32(max(1, configuration.maxConnectionsPerHost))
        config.http_version = switch configuration.httpVersion {
        case .automatic: GAB_HTTP_AUTOMATIC
        case .http1: GAB_HTTP_1_1
        case .http3: GAB_HTTP_3
        }
        config.ws_ping_interval = max(0, configuration.webSocketPingInterval)
        if let agent = configuration.userAgent, !isFieldValue(agent) {
            raw = nil   // the C client refuses it too; NUL would cut the C string short
            network = nil
            return
        }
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
        network = raw.map { NetworkWatch(client: $0) }
    }

    deinit {
        network?.stop()
        gab_client_destroy(raw)
    }

    /// The C client; throws when it could not be created.
    func client() throws -> OpaquePointer {
        // nil for a bad user agent, which validate(_:), called first, reports
        guard let raw else { throw Error(.internal, "the client could not be created") }
        return raw
    }

    /// Throws `.invalidArgument` for what the C core refuses or a NUL would cut short: a
    /// method or header name that is not an HTTP token, a header value or user agent
    /// with a control character other than tab, or a blank `Host`, `Content-Length` or
    /// `Transfer-Encoding`. Runs before a stub transport as well, so
    /// tests catch what would fail on the network. WebSockets ignore the method and
    /// refuse a body file. A body file that is not on the device (dataless, as an
    /// iCloud file not downloaded yet) is refused too.
    func validate(_ request: Request, webSocket: Bool = false) throws {
        if webSocket, request.bodyFile != nil {
            throw Error(.invalidArgument, "a WebSocket cannot send a body file")
        }
        if let file = request.bodyFile {
            guard request.body == nil else { throw Error(.invalidArgument, "a request has a body or a body file, not both") }
            guard request.method != .head else { throw Error(.invalidArgument, "a HEAD request cannot send a body file") }
            let type = try? FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
            guard file.isFileURL, type == .typeRegular, FileManager.default.isReadableFile(atPath: file.path) else {
                throw Error(.invalidArgument, "cannot read the body file \(file.path)")
            }
            // the network thread reads the file: a download on that read would hold up every request
            var info = stat()
            if stat(file.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) != 0 {
                throw Error(.invalidArgument, "the body file \(file.path) is not on the device (download it first)")
            }
        }
        if let agent = configuration.userAgent, !isFieldValue(agent) {
            throw Error(.invalidArgument, "the user agent holds a control character")
        }
        let method = request.method.rawValue
        if !webSocket, !method.isEmpty, !isToken(method) {
            throw Error(.invalidArgument, "the method \(method.debugDescription) is not an HTTP token")
        }
        for header in request.headers {
            guard isToken(header.name) else {
                throw Error(.invalidArgument, "the header name \(header.name.debugDescription) is not an HTTP token")
            }
            guard isFieldValue(header.value) else {   // the value may be a secret: not in the message
                throw Error(.invalidArgument, "the value of header \(header.name) holds a control character")
            }
            if header.value.allSatisfy({ $0 == " " || $0 == "\t" }),
               ["Host", "Content-Length", "Transfer-Encoding"].contains(where: {
                   $0.caseInsensitiveCompare(header.name) == .orderedSame
               }) {
                throw Error(.invalidArgument, "the header \(header.name) is empty")
            }
        }
    }

    /// Low level: sends the request as is and collects the whole body. No base
    /// URL, auth, retries or status check; error statuses are returned.
    ///
    /// `uploadProgress` gets the body bytes sent so far and the body size, each time more
    /// are sent, until the whole body is sent (not when the server answers before); it
    /// runs on the network thread, so keep it short. After a redirect that sends the body
    /// again, or when the request is sent again on a new connection, it starts again from 0.
    public func data(for request: Request,
                     uploadProgress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)? = nil) async throws -> Response {
        try Task.checkCancellation()
        try validate(request)
        let call = Call(client: try client(), streaming: nil)
        call.uploadProgress = uploadProgress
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
    /// The stream keeps the client alive until it ends.
    public func stream(for request: Request) async throws -> (Response, AsyncThrowingStream<Data, Swift.Error>) {
        try Task.checkCancellation()
        try validate(request)
        let (body, bodyContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let call = Call(client: try client(), streaming: bodyContinuation)
        // releasing the client would cancel the transfer, so the body keeps it alive
        bodyContinuation.onTermination = { _ in withExtendedLifetime(self) { call.cancel() } }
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
    /// One HTTP header line.
    public struct Header: Sendable, Equatable {
        /// Header name, compared case-insensitively.
        public var name: String
        /// Header value. An empty value, or one of only spaces and tabs, is sent as an
        /// empty header, in place of a header of that name that the network layer adds
        /// itself; for `Host`, `Content-Length` and `Transfer-Encoding` it is refused
        /// with `.invalidArgument`.
        public var value: String

        /// Creates a header.
        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// A request exactly as it goes on the wire.
    public struct Request: Sendable {
        /// HTTP method.
        public var method: Method
        /// Absolute http or https URL, query included (ws or wss for ``Gabriel/webSocket(for:)``).
        public var url: URL
        /// Headers in the order they are sent.
        public var headers: [Header] = []
        /// Request body; nil sends none.
        public var body: Data?
        /// A file sent as the body in place of ``body``, read from disk in pieces while it
        /// is sent, so it is never held in memory. It must be a local regular file that does
        /// not change while it is sent. It is read on the client's network thread, so a file
        /// in iCloud Drive that is not downloaded yet throws `.invalidArgument`. A read that
        /// fails, or a file that got shorter, throws `.internal`. Setting both this and
        /// ``body``, or this with HEAD, throws `.invalidArgument`.
        public var bodyFile: URL?
        /// Whole transfer, seconds; 0 means no limit.
        public var timeout: TimeInterval = 60
        /// 0 returns redirects instead of following them. Gabriel follows 301, 302, 303,
        /// 307 and 308; other responses, 300 and 304 too, are returned.
        ///
        /// After a redirect to another origin (scheme, host or port), only these of the
        /// request headers are sent: `Accept`, `Accept-Language`, `Content-Language`,
        /// `Range`, `If-Range`, `If-None-Match`, `If-Modified-Since`, `If-Match`,
        /// `If-Unmodified-Since`, `Last-Event-ID`, `Cache-Control`, and `Content-Type` and
        /// `Content-Encoding` while a body is sent. This also holds for every later
        /// redirect, even one back to the first origin. So `Authorization`, cookies and
        /// API keys never reach a server you did not name. A change of scheme counts:
        /// a redirect from `http` to `https` on the same host drops them too, so use an
        /// `https` URL from the start. The user agent of the configuration is still sent.
        ///
        /// 301 and 302 turn `POST` into `GET`, and 303 every method but `GET` and `HEAD`,
        /// without the body. Other redirects send the same method and body again, also to
        /// another origin, as browsers do: a secret in the body goes with it.
        /// A request to an `https` URL never follows a redirect to `http`: it throws
        /// `.protocolError`, so that it is not sent unencrypted.
        public var maxRedirects: Int = 10

        /// Creates a request with a 60 s timeout that follows up to 10 redirects.
        public init(method: Method = .get, url: URL, body: Data? = nil) {
            self.method = method
            self.url = url
            self.body = body
        }

        /// Value of the last header with this name, ignoring case.
        public func value(forHeader name: String) -> String? {
            headers.last { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }

        /// Replaces every header with this name; nil removes it.
        public mutating func setValue(_ value: String?, forHeader name: String) {
            headers.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if let value { headers.append(Header(name: name, value: value)) }
        }
    }

    /// Status, headers and body of a response, with its timing.
    public struct Response: Sendable {
        /// Final status code, after redirects.
        public var status: Int
        /// Headers of the final response, in the order received.
        public var headers: [Header]
        /// Decoded body: gzip and other encodings already removed.
        public var body: Data
        /// Effective URL after redirects.
        public var url: URL?
        /// 10, 11, 20 or 30.
        public var httpVersion: Int
        /// Timing and sizes of the transfer; zero for stubs.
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

        /// Whether the status is in 200..<300.
        public var isSuccess: Bool { (200..<300).contains(status) }
        /// The body as UTF-8 text.
        public var text: String { String(decoding: body, as: UTF8.self) }

        /// Value of the first header with this name, ignoring case.
        public func value(forHeader name: String) -> String? { values(forHeader: name).first }

        /// Values of every header with this name, ignoring case.
        public func values(forHeader name: String) -> [String] {
            headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
        }

        /// Decodes the body as JSON.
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

    /// Where the time of a request went. Times are seconds since the start.
    public struct Metrics: Sendable {
        /// DNS resolution done.
        public var nameLookup: TimeInterval
        /// TCP connection established; for HTTP/3 the QUIC handshake done.
        public var connect: TimeInterval
        /// TLS handshake done (within the QUIC handshake for HTTP/3); 0 for plain HTTP.
        public var tlsHandshake: TimeInterval
        /// First response byte received.
        public var firstByte: TimeInterval
        /// Whole transfer finished.
        public var total: TimeInterval
        /// Request body bytes sent.
        public var bytesSent: UInt64
        /// Response body bytes received, after decoding.
        public var bytesReceived: UInt64
        /// Redirects followed.
        public var redirects: Int
        /// Whether an open connection was reused instead of opening a new one.
        public var reusedConnection: Bool

        static let zero = Metrics(nameLookup: 0, connect: 0, tlsHandshake: 0, firstByte: 0, total: 0,
                                  bytesSent: 0, bytesReceived: 0, redirects: 0, reusedConnection: false)
    }

    /// Everything that can go wrong, in one type. `.http` carries the response
    /// of a status outside 200..<300; the rest are transport failures.
    /// Cancellation is reported as CancellationError.
    public struct Error: Swift.Error, Sendable, CustomStringConvertible {
        /// What went wrong.
        public enum Kind: Sendable, Equatable {
            /// `http`: the server answered with an error status, see ``Gabriel/Error/response``.
            /// `decoding`: a successful response whose body is not the type asked for; the
            /// message names the failing key path and ``Gabriel/Error/response`` holds the body.
            /// The rest are transport failures: `timeout`, `resolve` (unknown host), `connect`
            /// (refused or unreachable), `tls` (handshake, certificate or pin), `tooManyRedirects`,
            /// `send`, `receive`, `protocolError` (malformed response), `invalidArgument` (a bad
            /// URL, a method or header name that is not an HTTP token, or a header value or
            /// user agent with a control character other than tab) and `internal`.
            case http, decoding, timeout, resolve, connect, tls, tooManyRedirects, send, receive, protocolError, invalidArgument, `internal`
        }

        /// What went wrong.
        public var kind: Kind
        /// Readable detail from the transport or the decoder; empty for `.http`.
        public var message: String
        /// The server's answer, for `.http` and `.decoding` errors.
        public var response: Response?
        /// Status of the response, for `.http` and `.decoding` errors.
        public var status: Int? { response?.status }

        /// Creates an error, for example in a stub transport.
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
            if let response, kind == .decoding { return "decoding: \(message); body: \(response.text.prefix(200))" }
            return message.isEmpty ? "\(kind)" : "\(kind): \(message)"
        }

        /// Worth another try: the connection, not the request, failed, and curl has not
        /// already sent the request again on new connections (it does so up to 5 times
        /// after a dropped reused connection or an HTTP/2 REFUSED_STREAM, then gives up).
        var isTransient: Bool {
            [.timeout, .connect, .send, .receive].contains(kind) && !message.hasPrefix("Connection died, tried")
        }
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
    /// Set before start; called on the network thread.
    var uploadProgress: (@Sendable (Int64, Int64) -> Void)?
    var responseContinuation: CheckedContinuation<Gabriel.Response, Swift.Error>?

    init(client: OpaquePointer, streaming: AsyncThrowingStream<Data, Swift.Error>.Continuation?) {
        self.client = client
        self.streaming = streaming
    }

    func start(_ request: Gabriel.Request) {
        let context = Unmanaged.passRetained(self).toOpaque()   // released in on_complete
        var callbacks = gab_callbacks(context: context, on_response: callOnResponse, on_data: callOnData,
                                      on_complete: callOnComplete,
                                      on_upload_progress: uploadProgress == nil ? nil : callOnUploadProgress,
                                      on_trailers: nil, on_body_wanted: nil)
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
                    if let file = request.bodyFile {
                        return file.path.withCString { path in
                            r.body_file = path
                            return gab_client_start(client, &r, &callbacks)
                        }
                    }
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

    /// `bytes` lives only during the call: it is copied once, into the stream or the body.
    fileprivate func didReceive(_ bytes: UnsafeRawBufferPointer) {
        if let streaming {
            streaming.yield(Data(bytes))
        } else {
            guard let start = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            lock.withLock { body.append(start, count: bytes.count) }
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
    call(context).didReceive(Gabriel.Response(response!.pointee))
}

extension Gabriel.Response {
    /// A response head from the C client, with an empty body.
    init(_ r: gab_response) {
        let headers = (0..<r.header_count).map {
            Gabriel.Header(name: String(cString: r.headers[$0].name), value: String(cString: r.headers[$0].value))
        }
        self.init(status: Int(r.status), headers: headers, body: Data(), url: URL(string: String(cString: r.url)),
                  httpVersion: Int(r.http_version), metrics: .zero)
    }
}

private func callOnData(_ context: UnsafeMutableRawPointer?, _ data: UnsafeRawPointer?, _ length: Int) {
    call(context).didReceive(UnsafeRawBufferPointer(start: data, count: length))
}

private func callOnUploadProgress(_ context: UnsafeMutableRawPointer?, _ sent: UInt64, _ total: UInt64) {
    call(context).uploadProgress?(Int64(sent), Int64(total))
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
        case GAB_ERR_HANDSHAKE: self = .http
        default: self = .internal
        }
    }
}

/// Whether `s` can be a header value: no control character but tab (RFC 9110 5.5).
func isFieldValue(_ s: String) -> Bool {
    !s.unicodeScalars.contains { ($0.value < 0x20 && $0 != "\t") || $0.value == 0x7F }
}

/// Whether `s` is an HTTP token (RFC 9110 5.6.2): a method or a header name.
func isToken(_ s: String) -> Bool {
    !s.isEmpty && s.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F && !#""(),/:;<=>?@[\]{}"#.utf8.contains($0) }
}

private func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let s else { return body(nil) }
    return s.withCString { body($0) }
}
