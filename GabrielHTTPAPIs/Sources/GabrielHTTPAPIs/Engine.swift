import CGabriel
import GabrielNet
import Synchronization

/// The C client of a GabrielHTTPClient and its copies, destroyed with the last of them.
/// `@unchecked`: the C client is thread-safe, and `raw` never changes.
final class Engine: @unchecked Sendable {
    /// nil when the configuration's user agent is invalid: every request then fails.
    let raw: OpaquePointer?
    /// Requests started and not completed yet.
    let live = Atomic(0)

    init(_ configuration: Gabriel.Configuration) {
        var config = gab_config_default()
        config.connect_timeout = configuration.connectTimeout
        config.max_connections_per_host = UInt32(max(1, configuration.maxConnectionsPerHost))
        config.http_version = switch configuration.httpVersion {
        case .automatic: GAB_HTTP_AUTOMATIC
        case .http1: GAB_HTTP_1_1
        case .http3: GAB_HTTP_3
        }
        // a NUL would cut the user agent short; the C client refuses other control characters
        if configuration.userAgent?.contains("\0") == true {
            raw = nil
            return
        }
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

    deinit {
        if let raw { gab_client_destroy(raw) }
    }
}

func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let string else { return body(nil) }
    return string.withCString(body)
}
