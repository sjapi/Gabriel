import CGabriel
import GabrielTestSupport
import Foundation
import Testing

/// A running in-process test server.
final class TestServer {
    let raw: OpaquePointer
    let scheme: String

    /// `http2` (with `tls`) also offers HTTP/2 through ALPN.
    init(tls: Bool = false, http2: Bool = false) {
        if tls {
            raw = ts_server_start_http2(Resources.path("server.pem"), Resources.path("server-key.pem"), http2)
            scheme = "https"
        } else {
            raw = ts_server_start(nil, nil)
            scheme = "http"
        }
    }

    /// HTTPS with HTTP/2 over TCP and HTTP/3 over QUIC on the same port number;
    /// with `blackhole` the UDP port drops every packet, like a network that blocks QUIC.
    /// QUIC is on 127.0.0.1, so curl's first QUIC attempt (to "localhost" as ::1) is
    /// refused; with `ipv6` QUIC is on ::1 instead and that first attempt succeeds.
    init(http3 blackhole: Bool, ipv6: Bool = false) {
        raw = ts_server_start_http3(Resources.path("server.pem"), Resources.path("server-key.pem"), blackhole, ipv6)
        scheme = "https"
    }

    deinit { ts_server_stop(raw) }

    var port: UInt16 { ts_server_port(raw) }
    var connections: UInt32 { ts_server_connections(raw) }
    var resumedSessions: UInt32 { ts_server_resumed_sessions(raw) }
    /// QUIC connections accepted.
    var h3Connections: UInt32 { ts_server_h3_connections(raw) }
    var h3Resumed: UInt32 { ts_server_h3_resumed(raw) }
    /// Requests received over HTTP/3.
    var h3Requests: UInt32 { ts_server_h3_requests(raw) }
    /// QUIC connections the server has closed.
    var h3Closed: UInt32 { ts_server_h3_closed(raw) }
    /// Closes every open QUIC connection at once, without GOAWAY.
    func closeQUICConnections() { ts_server_h3_close_connections(raw) }
    func refuseQUIC(afterMilliseconds ms: Int32) { ts_server_h3_refuse_after(raw, ms) }
    func delayTLS(milliseconds ms: Int32) { ts_server_set_tls_delay(raw, ms) }
    /// New TLS connections use TLS 1.2 at most; call before any request.
    func limitToTLS12() { ts_server_set_max_tls(raw, true) }
    /// Requests seen with this key by the counting routes (/flaky, /h2/refuse, ...).
    func hits(_ key: Int32) -> UInt32 { ts_server_hits(raw, key) }

    /// TLS tests use "localhost" so the certificate's name matches.
    func url(_ path: String) -> String {
        "\(scheme)://\(scheme == "https" ? "localhost" : "127.0.0.1"):\(port)\(path)"
    }
}

enum Resources {
    static func path(_ file: String) -> String {
        let name = (file as NSString).deletingPathExtension, ext = (file as NSString).pathExtension
        return Bundle.module.path(forResource: name, ofType: ext, inDirectory: "Fixtures")!
    }

    static var pin: String {
        try! String(contentsOfFile: path("server-pin.txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Owns a gab_client for one test.
final class Client {
    let raw: OpaquePointer
    /// Callback contexts are unretained, so the client keeps them alive until it is destroyed.
    private var started: [AnyObject] = []
    private let startedLock = NSLock()

    init(_ configure: (inout gab_config) -> Void = { _ in }) {
        var config = gab_config_default()
        configure(&config)
        raw = gab_client_create(&config)
    }

    /// Variant that keeps C strings alive while the config is used.
    convenience init(caFile: String? = nil, pin: String? = nil, connectTimeout: Double = 0, userAgent: String? = nil,
                     httpVersion: gab_http_version = GAB_HTTP_AUTOMATIC, pingInterval: Double = 0) {
        self.init { config in
            config.http_version = httpVersion
            config.ws_ping_interval = pingInterval
            config.connect_timeout = connectTimeout
            config.ca_file = caFile.map { UnsafePointer(strdup($0)) }
            config.pinned_public_key = pin.map { UnsafePointer(strdup($0)) }
            config.user_agent = userAgent.map { UnsafePointer(strdup($0)) }
        }
    }

    deinit { gab_client_destroy(raw) }   // completes every started request before returning

    /// Starts a request and returns its recorder; strings are copied by the client.
    /// With `bodyStream` the body is written through `recorder.onBodyWanted` (BodyWriter);
    /// `bodyLength` 0 means its length is not known.
    @discardableResult
    func start(_ url: String, method: String = "GET", headers: [(String, String)] = [], body: Data? = nil,
               bodyFile: String? = nil, bodyStream: Bool = false, bodyLength: Int = 0, timeout: Double = 10,
               maxRedirects: UInt32 = 10, tls: (min: gab_tls_version, max: gab_tls_version) = (GAB_TLS_DEFAULT, GAB_TLS_DEFAULT),
               recorder: Recorder = Recorder()) -> Recorder {
        let names = headers.map { strdup($0.0)! }, values = headers.map { strdup($0.1)! }
        defer { (names + values).forEach { free($0) } }
        var cHeaders = zip(names, values).map { gab_header(name: $0, value: $1) }
        var callbacks = recorder.callbacks
        // C strings must outlive gab_client_start, which copies them
        let start: () -> gab_task = {
            method.withCString { cMethod in
                url.withCString { cURL in
                    cHeaders.withUnsafeMutableBufferPointer { h in
                        var request = gab_request_make(cMethod, cURL)
                        request.timeout = timeout
                        request.max_redirects = maxRedirects
                        request.tls_min = tls.min
                        request.tls_max = tls.max
                        request.headers = UnsafePointer(h.baseAddress)
                        request.header_count = h.count
                        let file = bodyFile.map { strdup($0)! }
                        defer { free(file) }
                        request.body_file = UnsafePointer(file)
                        request.body_stream = bodyStream
                        if bodyStream { request.body_length = bodyLength }
                        guard let body else { return gab_client_start(self.raw, &request, &callbacks) }
                        return body.withUnsafeBytes { b in
                            request.body = b.baseAddress ?? UnsafeRawPointer(bitPattern: 1)
                            request.body_length = b.count
                            return gab_client_start(self.raw, &request, &callbacks)
                        }
                    }
                }
            }
        }
        startedLock.withLock { started.append(recorder) }
        recorder.task = start()
        return recorder
    }

    /// Keeps a callback context alive until the client is destroyed.
    func retain(_ object: AnyObject) { startedLock.withLock { started.append(object) } }

    /// Runs a request to completion.
    func fetch(_ url: String, method: String = "GET", headers: [(String, String)] = [], body: Data? = nil,
               bodyFile: String? = nil, timeout: Double = 10, maxRedirects: UInt32 = 10,
               tls: (min: gab_tls_version, max: gab_tls_version) = (GAB_TLS_DEFAULT, GAB_TLS_DEFAULT),
               recorder: Recorder = Recorder()) -> Recorder {
        let r = start(url, method: method, headers: headers, body: body, bodyFile: bodyFile, timeout: timeout,
                      maxRedirects: maxRedirects, tls: tls, recorder: recorder)
        #expect(r.wait(), "request did not complete")
        return r
    }
}

/// Records callbacks of one request. Callbacks arrive on the client's network thread.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    /// Optional detector shared by the recorders of one client.
    let monitor: OverlapMonitor?

    /// With `progress`, records every on_upload_progress call; with `trailers`, on_trailers.
    init(monitor: OverlapMonitor? = nil, progress: Bool = false, trailers: Bool = false) {
        self.monitor = monitor
        self.recordsProgress = progress
        self.recordsTrailers = trailers
    }

    private let recordsProgress: Bool
    private let recordsTrailers: Bool
    /// Runs on the network thread after each recorded progress call, with the bytes sent.
    var onProgress: (@Sendable (UInt64) -> Void)?
    /// Runs on the network thread after on_response is recorded.
    var onResponse: (@Sendable () -> Void)?
    private var _progress: [(sent: UInt64, total: UInt64)] = []
    var progress: [(sent: UInt64, total: UInt64)] { lock.withLock { _progress } }

    private var _task: gab_task = 0
    var task: gab_task {
        get { lock.withLock { _task } }
        set { lock.withLock { _task = newValue } }
    }
    /// Runs on the network thread after each on_body_wanted is recorded, with its task and
    /// offset; set before the start. The first can come before `task` is set.
    var onBodyWanted: (@Sendable (gab_task, UInt64) -> Void)?
    private var _wanted: [UInt64] = []
    /// The offsets passed to on_body_wanted.
    var wanted: [UInt64] { lock.withLock { _wanted } }
    private var _events: [String] = []
    private var _status: Int = 0
    private var _httpVersion: Int = 0
    private var _url: String = ""
    private var _headers: [(String, String)] = []
    private var _trailers: [(String, String)] = []
    private var _body: Data = Data()
    private var _chunks: Int = 0
    private var _error: gab_error? = nil
    private var _message: String = ""
    private var _metrics: gab_metrics = gab_metrics()
    private var _completions: Int = 0

    // read under the lock: the callbacks write these on the network thread
    var events: [String] { lock.withLock { _events } }
    var status: Int { lock.withLock { _status } }
    var httpVersion: Int { lock.withLock { _httpVersion } }
    var url: String { lock.withLock { _url } }
    var headers: [(String, String)] { lock.withLock { _headers } }
    var trailers: [(String, String)] { lock.withLock { _trailers } }
    var body: Data { lock.withLock { _body } }
    var chunks: Int { lock.withLock { _chunks } }
    var error: gab_error? { lock.withLock { _error } }
    var message: String { lock.withLock { _message } }
    var metrics: gab_metrics { lock.withLock { _metrics } }
    var completions: Int { lock.withLock { _completions } }

    var text: String { String(decoding: body, as: UTF8.self) }

    func header(_ name: String) -> [String] {
        headers.filter { $0.0.caseInsensitiveCompare(name) == .orderedSame }.map(\.1)
    }

    func wait(_ seconds: Double = 15) -> Bool { done.wait(timeout: .now() + seconds) == .success }

    private func enter() { monitor?.enter() }
    private func leave() { monitor?.leave() }

    var callbacks: gab_callbacks {
        gab_callbacks(
            context: Unmanaged.passUnretained(self).toOpaque(),
            on_response: { ctx, response in
                let r = Unmanaged<Recorder>.fromOpaque(ctx!).takeUnretainedValue()
                r.enter()
                let p = response!.pointee
                let headers = (0..<p.header_count).map { i in
                    (String(cString: p.headers[i].name), String(cString: p.headers[i].value))
                }
                r.lock.withLock {
                    r._events.append("response")
                    r._status = Int(p.status)
                    r._httpVersion = Int(p.http_version)
                    r._url = String(cString: p.url)
                    r._headers = headers
                }
                r.onResponse?()
                r.leave()
            },
            on_data: { ctx, data, length in
                let r = Unmanaged<Recorder>.fromOpaque(ctx!).takeUnretainedValue()
                r.enter()
                r.lock.withLock {
                    if r._events.last != "data" { r._events.append("data") }
                    r._body.append(data!.assumingMemoryBound(to: UInt8.self), count: length)
                    r._chunks += 1
                }
                r.leave()
            },
            on_complete: { ctx, error, message, metrics in
                let r = Unmanaged<Recorder>.fromOpaque(ctx!).takeUnretainedValue()
                r.enter()
                r.lock.withLock {
                    r._events.append("complete")
                    r._error = error
                    r._message = message.map { String(cString: $0) } ?? ""
                    r._metrics = metrics!.pointee
                    r._completions += 1
                }
                r.leave()
                r.done.signal()
            },
            on_upload_progress: recordsProgress ? { ctx, sent, total in
                let r = Unmanaged<Recorder>.fromOpaque(ctx!).takeUnretainedValue()
                r.lock.withLock { r._progress.append((sent, total)) }
                r.onProgress?(sent)
            } : nil,
            on_trailers: recordsTrailers ? { ctx, fields, count in
                let r = Unmanaged<Recorder>.fromOpaque(ctx!).takeUnretainedValue()
                let trailers = (0..<count).map { (String(cString: fields![$0].name), String(cString: fields![$0].value)) }
                r.lock.withLock {
                    r._events.append("trailers")
                    r._trailers = trailers
                }
            } : nil,
            on_body_wanted: onBodyWanted == nil ? nil : { ctx, task, offset in
                let r = Unmanaged<Recorder>.fromOpaque(ctx!).takeUnretainedValue()
                r.lock.withLock { r._wanted.append(offset) }
                r.onBodyWanted?(task, offset)
            })
    }
}

/// The byte pattern served by /bytes/<n>.
func pattern(_ n: Int) -> Data { Data((0..<n).map { UInt8(($0 * 31) % 251) }) }

let liveTestsEnabled = ProcessInfo.processInfo.environment["GABRIEL_OFFLINE"] == nil

/// Counts callbacks that run while another callback of the same client is running.
final class OverlapMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private(set) var overlaps = 0

    func enter() {
        lock.withLock {
            if active > 0 { overlaps += 1 }
            active += 1
        }
        usleep(200)   // widen the window so overlapping callbacks would be caught
    }

    func leave() { lock.withLock { active -= 1 } }
}
