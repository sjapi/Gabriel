import CGabriel
import Foundation
import GabrielNet
@_exported import HTTPAPIs
import HTTPTypes
import NetworkTypes

/// An `HTTPClient` of the proposed Swift HTTP API, on Gabriel's C client (libcurl): HTTP/1.1,
/// HTTP/2 and HTTP/3, request and response bodies streamed with backpressure, and trailers.
///
/// ```swift
/// let client = GabrielHTTPClient(configuration: configuration)
/// let request = HTTPRequest(method: .get, scheme: "https", authority: "example.com", path: "/")
/// try await client.perform(request: request) { response, body in ... }
/// ```
///
/// Copies share one C client, and so its connections; it closes them when the last copy goes.
@available(anyAppleOS 27.0, *)
public struct GabrielHTTPClient: HTTPClient {
    let engine: Engine
    private let timeout: TimeInterval

    /// A client with the transport settings of a Gabriel configuration: `userAgent`, `caFile`,
    /// `pinnedPublicKey`, `connectTimeout`, `maxConnectionsPerHost` and `httpVersion`, and
    /// `timeout` as the default ``RequestOptions/timeout``. The rest of a configuration
    /// (base URL, headers, auth, retry, hooks) belongs to `Gabriel` and is not used: an
    /// `HTTPRequest` is complete.
    public init(configuration: Gabriel.Configuration = Gabriel.Configuration()) {
        engine = Engine(configuration)
        timeout = configuration.timeout
    }

    /// Options of one request.
    public struct RequestOptions: HTTPClientCapability.TLSVersionSelection {
        /// The lowest TLS version an `https` request may use.
        public var minimumTLSVersion: TLSVersion = .v1_2
        /// The highest TLS version an `https` request may use. `.v1_2` keeps an `.http3`
        /// client on TCP: QUIC is TLS 1.3 only.
        public var maximumTLSVersion: TLSVersion = .v1_3
        /// Redirects to follow (301, 302, 303, 307, 308); 0 returns the redirect itself.
        /// One more ends the request with a `.tooManyRedirects` error.
        public var maximumRedirects = 10
        /// The whole request, including reading the body; nil: no limit. Zero or less is an
        /// `.invalidArgument` error.
        public var timeout: Duration? = .seconds(60)

        /// The defaults; change fields afterwards.
        public init() {}
    }

    /// The configuration's `timeout`, and the defaults of ``RequestOptions`` for the rest.
    public var defaultRequestOptions: RequestOptions {
        var options = RequestOptions()
        // as Gabriel: 0 is no limit; nor is more than a Duration can hold (.infinity)
        options.timeout = timeout > 0 && timeout < Transfer.longestTimeout ? .seconds(timeout) : nil
        return options
    }

    /// Sends `request` and passes the response head and a reader of its body to
    /// `responseHandler`. Leaving the handler before the end of the body cancels the rest.
    /// Errors are `Gabriel.Error` (a transport failure), `CancellationError`, or what the
    /// body or the handler throws; an HTTP error status is a response, not an error.
    ///
    /// A body with `knownLength` 0 is sent empty (`Content-Length: 0`) without running its
    /// producer; a negative `knownLength` is an `.invalidArgument` error. So is a request whose
    /// path does not start with "/", or whose headers contradict the length of its body: a
    /// `Transfer-Encoding`, or a `Content-Length` that is not `knownLength`.
    public func perform<Return: ~Copyable>(
        request: HTTPRequest,
        body: consuming HTTPClientRequestBody<Writer>?,
        options: RequestOptions,
        responseHandler: (HTTPResponse, consuming Reader) async throws -> Return
    ) async throws -> Return {
        let url = try Self.url(of: request)
        let transfer = Transfer(engine)
        let body = body
        var result: Result<Return, any Error>? = nil
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                do {
                    if try transfer.start(request, url: url, body: body, options: options), let body {
                        group.addTask { await transfer.send(body) }
                    }
                    let response = try await transfer.response()
                    result = .success(try await responseHandler(response, Reader(transfer)))
                } catch {
                    result = .failure(error)
                }
                transfer.cancel()   // the rest of a body the handler did not read
                await transfer.completion()
                group.cancelAll()   // a body still waiting for something of its own
            }
        } onCancel: {
            transfer.cancel()
        }
        return try result!.get()
    }

    /// `scheme://authority/path` of an http or https request.
    private static func url(of request: HTTPRequest) throws -> String {
        guard let scheme = request.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw Gabriel.Error(.invalidArgument, "the scheme is not http or https")
        }
        // spaces around the authority are not part of it
        guard let authority = request.authority?.trimmingCharacters(in: .whitespaces), !authority.isEmpty else {
            throw Gabriel.Error(.invalidArgument, "the request has no authority")
        }
        // "@other.example/" would move the request, credentials included, to another host
        let path = request.path ?? "/"
        guard path.hasPrefix("/") else {
            throw Gabriel.Error(.invalidArgument, "the path does not start with \"/\"")
        }
        return "\(scheme)://\(authority)\(path)"
    }
}
