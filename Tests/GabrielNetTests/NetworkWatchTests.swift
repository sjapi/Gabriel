import CGabriel
@testable import GabrielNet
import GabrielTestSupport
import Foundation
import Testing

/// Resets the client's connections once the server has accepted one, on a thread of its
/// own: the cooperative pool can be too busy with other tests to do it in time. The
/// thread keeps the client alive until it is done.
func resetOnceOnTheWire(_ server: Server, _ api: Gabriel) {
    Thread.detachNewThread {
        let deadline = Date().addingTimeInterval(20)
        while server.connections == 0 && Date() < deadline { usleep(5_000) }
        usleep(100_000)
        if let raw = api.raw { gab_client_reset_connections(raw) }
    }
}

@Suite struct NetworkWatchTests {
    typealias Snapshot = NetworkWatch.Snapshot
    let wifi = Snapshot(satisfied: true, interfaces: ["en0", "pdp_ip0"])
    let cellular = Snapshot(satisfied: true, interfaces: ["pdp_ip0"])
    let none = Snapshot(satisfied: false, interfaces: [])

    /// Feeds the snapshots in order, from nothing seen; returns whether each one resets.
    func resets(_ snapshots: [Snapshot]) -> [Bool] {
        var seen: Set<String> = []
        return snapshots.map { NetworkWatch.connectionsLost(seen: &seen, now: $0) }
    }

    @Test func leavingWiFiForCellularLosesTheConnections() {
        #expect(resets([wifi, cellular]) == [false, true])
    }

    @Test func losingEveryNetworkLosesTheConnections() {
        #expect(resets([wifi, none]) == [false, true])
        #expect(resets([cellular, none]) == [false, true])
    }

    @Test func losingAnInterfaceThatWasOnceThePreferredOneLosesTheConnections() {
        // a connection made on cellular before Wi-Fi came stays on cellular
        let wifiOnly = Snapshot(satisfied: true, interfaces: ["en0"])
        #expect(resets([cellular, wifi, wifiOnly]) == [false, false, true])
    }

    @Test func losingAnInterfaceThatWasNeverThePreferredOneKeepsTheConnections() {
        // on Wi-Fi with cellular only available, new connections all go through Wi-Fi
        let wifiOnly = Snapshot(satisfied: true, interfaces: ["en0"])
        #expect(resets([wifi, wifiOnly]) == [false, false])
        #expect(resets([wifi, wifiOnly, cellular]) == [false, false, true])
    }

    @Test func joiningWiFiKeepsTheCellularConnections() {
        #expect(resets([cellular, wifi]) == [false, false])
    }

    @Test func anInterfaceSeenSinceTheLastResetCountsAfterItIsNoLongerPreferred() {
        // joined Wi-Fi, then left it: connections made on Wi-Fi in between are lost
        #expect(resets([cellular, wifi, cellular]) == [false, false, true])
    }

    @Test func leavingWiFiAgainAfterAResetLosesTheConnectionsAgain() {
        // after the reset on cellular, Wi-Fi coming back changes nothing; leaving it again resets
        #expect(resets([wifi, cellular, cellular, wifi, cellular]) == [false, true, false, false, true])
    }

    @Test func aVPNOnTopKeepsTheConnectionsAndItsEndLosesThem() {
        let vpn = Snapshot(satisfied: true, interfaces: ["utun3", "en0", "pdp_ip0"])
        #expect(resets([wifi, vpn, wifi]) == [false, false, true])
    }

    @Test func theFirstUpdateAndComingBackAfterNoNetworkLoseNothing() {
        #expect(resets([wifi]) == [false])
        #expect(resets([none, wifi]) == [false, false])
        #expect(resets([wifi, none, wifi]) == [false, true, false])
        #expect(resets([wifi, wifi]) == [false, false])
        #expect(resets([none, none]) == [false, false])
    }

    @Test func aGETInFlightWhenTheNetworkIsGoneIsRetriedOnANewConnection() async throws {
        let server = Server()
        let api = Gabriel(baseURL: server.url("/")) { $0.retry = Gabriel.Retry(baseDelay: 0.01) }
        resetOnceOnTheWire(server, api)
        let start = Date()
        let response = try await api.get("delay/2000")
        #expect(response.isSuccess)
        #expect(server.connections == 2)
        #expect(Date().timeIntervalSince(start) < 30)   // the timeout is 60 s; a busy CI machine took 8.4 s
    }

    @Test func aPOSTInFlightWhenTheNetworkIsGoneThrowsReceive() async throws {
        let server = Server()
        let api = Gabriel(baseURL: server.url("/"))
        resetOnceOnTheWire(server, api)
        await #expect { try await api.post("delay/2000") } throws: {
            ($0 as? Gabriel.Error)?.kind == .receive && ($0 as? Gabriel.Error)?.message == "the network changed"
        }
    }
}
