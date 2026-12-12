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

    @Test func leavingWiFiForCellularLosesTheConnections() {
        #expect(NetworkWatch.connectionsLost(from: wifi, to: cellular))
    }

    @Test func losingEveryNetworkLosesTheConnections() {
        #expect(NetworkWatch.connectionsLost(from: wifi, to: none))
        #expect(NetworkWatch.connectionsLost(from: cellular, to: none))
    }

    @Test func aBriefChangeOnTheSameInterfaceKeepsTheConnections() {
        let reordered = Snapshot(satisfied: true, interfaces: ["en0"])
        #expect(!NetworkWatch.connectionsLost(from: wifi, to: reordered))
    }

    @Test func joiningWiFiKeepsTheCellularConnections() {
        let both = Snapshot(satisfied: true, interfaces: ["en0", "pdp_ip0"])
        #expect(!NetworkWatch.connectionsLost(from: cellular, to: both))
    }

    @Test func aVPNOnTopKeepsTheConnectionsAndItsEndLosesThem() {
        let vpn = Snapshot(satisfied: true, interfaces: ["utun3", "en0"])
        #expect(!NetworkWatch.connectionsLost(from: wifi, to: vpn))
        #expect(NetworkWatch.connectionsLost(from: vpn, to: wifi))
    }

    @Test func theFirstUpdateAndComingBackAfterNoNetworkLoseNothing() {
        #expect(!NetworkWatch.connectionsLost(from: nil, to: wifi))
        #expect(!NetworkWatch.connectionsLost(from: none, to: wifi))
        #expect(!NetworkWatch.connectionsLost(from: wifi, to: wifi))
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
