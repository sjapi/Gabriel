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

    /// Whether connections made since the last reset cannot all work on `now`, given the
    /// interfaces `seen` since then (or since the start); updates `seen`. A connection
    /// may use any interface seen in that time, not only the preferred one, so losing any
    /// of them counts, as does losing the network. An interface that is only added
    /// counts not: connections on the others still work. Gateways and addresses do not
    /// count either: they change for a moment too often (router adverts, DHCP renewals),
    /// and a reset fails uploads in flight. Moving to another Wi-Fi network drops the
    /// interface for a moment, which counts.
    static func connectionsLost(seen: inout Set<String>, now: Snapshot) -> Bool {
        guard now.satisfied else {
            defer { seen = [] }   // nothing is left to lose until the network is back
            return !seen.isEmpty
        }
        let current = Set(now.interfaces)
        if seen.isSubset(of: current) {
            seen.formUnion(current)
            return false
        }
        seen = current   // after the reset, connections are made only on these
        return true
    }

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var client: OpaquePointer?
    private var seen: Set<String> = []   // interfaces seen since the last reset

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
            if Self.connectionsLost(seen: &seen, now: now), let client { gab_client_reset_connections(client) }
        }
    }
}
