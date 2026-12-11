import Foundation
import GabrielNet
import Security

/// Same settings for every client (as in the 2026-12-07 benchmark).
enum Settings {
    static let timeout: TimeInterval = 30
    static let connectionsPerHost = 6
    /// The local test CA, which is not in the system store: Gabriel gets it as `caFile`,
    /// URLSession as the only anchor in a trust delegate. PERF_CA is the path of its PEM (macOS);
    /// PERF_CA_BASE64 is its DER in base64 on one line, for a phone or simulator that cannot read
    /// the Mac's files. Without either, both clients use the system store.
    static let caFile: String? = {
        let env = ProcessInfo.processInfo.environment
        if let path = env["PERF_CA"] { return path }
        guard let base64 = env["PERF_CA_BASE64"], Data(base64Encoded: base64) != nil else { return nil }
        var lines = ["-----BEGIN CERTIFICATE-----"]
        var rest = Substring(base64)
        while !rest.isEmpty { lines.append(String(rest.prefix(64))); rest = rest.dropFirst(64) }
        lines.append("-----END CERTIFICATE-----")
        let path = NSTemporaryDirectory() + "perf-ca.pem"
        guard (try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)) != nil else { return nil }
        return path
    }()

    static func urlSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpMaximumConnectionsPerHost = connectionsPerHost
        return configuration
    }

    static let anchors: [SecCertificate]? = {
        guard let caFile, let pem = try? String(contentsOfFile: caFile, encoding: .utf8) else { return nil }
        let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: base64), let cert = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
        return [cert]
    }()
}

public struct Reply: Sendable {
    var bytes: Int
    var proto: String
}

struct BadStatus: Error { var status: Int }

protocol Client: AnyObject, Sendable {
    var name: String { get }
    func send(_ url: URL) async throws -> Reply
    func close()
}

final class GabrielClient: Client {
    let name: String
    private let api: Gabriel

    init(_ version: Gabriel.HTTPVersion) {
        name = version == .http3 ? "Gabriel h3" : version == .http1 ? "Gabriel h1" : "Gabriel"
        api = Gabriel {
            $0.retry = .none
            $0.timeout = Settings.timeout
            $0.maxConnectionsPerHost = Settings.connectionsPerHost
            $0.httpVersion = version
            $0.caFile = Settings.caFile
        }
    }

    func send(_ url: URL) async throws -> Reply {
        // get throws for a status outside 2xx, as URLSessionClient does: report both the same way
        let response: Gabriel.Response
        do { response = try await api.get(url.absoluteString) } catch let error as Gabriel.Error where error.kind == .http {
            throw BadStatus(status: error.status ?? 0)
        }
        let proto = switch response.httpVersion {
        case 30: "h3"
        case 20: "h2"
        case 11: "http/1.1"
        default: "v\(response.httpVersion)"
        }
        return Reply(bytes: response.body.count, proto: proto)
    }

    func close() {}
}

final class URLSessionClient: NSObject, Client, URLSessionDelegate, @unchecked Sendable {
    let name: String
    private var session: URLSession!
    private let assumeHTTP3: Bool

    init(assumeHTTP3: Bool) {
        self.assumeHTTP3 = assumeHTTP3
        name = assumeHTTP3 ? "URLSession h3" : "URLSession"
        super.init()
        session = URLSession(configuration: Settings.urlSessionConfiguration(),
                             delegate: Settings.anchors == nil ? nil : self, delegateQueue: nil)
    }

    /// Only with PERF_CA or PERF_CA_BASE64: trusts the local test CA, still checking the chain and the host name.
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let anchors = Settings.anchors, let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        SecTrustSetAnchorCertificates(trust, anchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }

    private final class Metrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var value = "?"
        var proto: String { lock.withLock { value } }
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            lock.withLock { value = metrics.transactionMetrics.last?.networkProtocolName ?? "?" }
        }
    }

    func send(_ url: URL) async throws -> Reply {
        var request = URLRequest(url: url)
        request.assumesHTTP3Capable = assumeHTTP3
        let metrics = Metrics()
        let (data, response) = try await session.data(for: request, delegate: metrics)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw BadStatus(status: status) }
        return Reply(bytes: data.count, proto: metrics.proto)
    }

    func close() { session.invalidateAndCancel() }
}

func makeClient(_ name: String) -> Client {
    switch name {
    case "Gabriel": GabrielClient(.automatic)
    case "Gabriel h3": GabrielClient(.http3)
    case "Gabriel h1": GabrielClient(.http1)
    case "URLSession": URLSessionClient(assumeHTTP3: false)
    case "URLSession h3": URLSessionClient(assumeHTTP3: true)
    default: fatalError("unknown client \(name)")
    }
}
