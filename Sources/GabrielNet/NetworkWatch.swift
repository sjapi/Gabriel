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
    /// interfaces `seen` since then (or since the start); updates `seen`. curl does not
    /// bind a connection to an interface: a new one goes through the preferred interface
    /// of the moment. So `seen` holds the preferred interface of each update since the
    /// last reset, and losing any of them counts, as does losing the network. Losing an
    /// interface that was only available, never preferred, counts not: no connection
    /// uses it, as when an iPhone on Wi-Fi loses cellular. An interface that is only
    /// added counts not either: connections on the others still work. Gateways and
    /// addresses do not count: they change for a moment too often (router adverts, DHCP
    /// renewals), and a reset fails uploads in flight. Moving to another Wi-Fi network
    /// drops the interface for a moment, which counts.
    static func connectionsLost(seen: inout Set<String>, now: Snapshot) -> Bool {
        guard now.satisfied else {
            defer { seen = [] }   // nothing is left to lose until the network is back
            return !seen.isEmpty
        }
        let preferred = now.interfaces.first.map { Set([$0]) } ?? []
        if seen.isSubset(of: Set(now.interfaces)) {
            seen.formUnion(preferred)
            return false
        }
        seen = preferred   // after the reset, connections are made only on this one
        return true
    }

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var client: OpaquePointer?
    private var seen: Set<String> = []   // preferred interfaces seen since the last reset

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
