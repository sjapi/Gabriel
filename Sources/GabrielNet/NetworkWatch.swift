import CGabriel
import Foundation
import Network

/// Watches the device's network and closes the client's connections when the network
/// they use is gone, as when an iPhone leaves Wi-Fi for cellular. Such a connection
/// often says nothing, so a request on it would wait for its whole timeout. Running
/// requests then fail with `.receive`, and idempotent ones are retried on a new
/// connection by the high-level API.
final class NetworkWatch: @unchecked Sendable {
    /// What identifies the network the connections use.
    struct Snapshot: Equatable {
        var satisfied: Bool
        /// Interface names, the preferred first (`en0` Wi-Fi, `pdp_ip0` cellular).
        var interfaces: [String]
    }

    /// Whether connections made on `old` cannot work on `new`. Only a lost interface or a
    /// lost network counts: gateways and addresses change for a moment too often (router
    /// adverts, DHCP renewals), and a reset fails uploads in flight. Moving to another
    /// Wi-Fi network drops the interface for a moment, which counts.
    static func connectionsLost(from old: Snapshot?, to new: Snapshot) -> Bool {
        guard let old, old.satisfied else { return false }   // nothing to lose, or already reset
        guard new.satisfied, let primary = old.interfaces.first else { return true }
        return !new.interfaces.contains(primary)
    }

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var client: OpaquePointer?
    private var last: Snapshot?

    init(client: OpaquePointer) {
        self.client = client
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path) }
        monitor.start(queue: DispatchQueue(label: "Gabriel.network"))
    }

    /// Call before the C client is destroyed: no reset follows.
    func stop() {
        lock.withLock { client = nil }
        monitor.cancel()
    }

    private func update(_ path: NWPath) {
        let now = Snapshot(satisfied: path.status == .satisfied,
                           interfaces: path.availableInterfaces.map(\.name))
        lock.withLock {
            defer { last = now }
            if let client, Self.connectionsLost(from: last, to: now) { gab_client_reset_connections(client) }
        }
    }
}
