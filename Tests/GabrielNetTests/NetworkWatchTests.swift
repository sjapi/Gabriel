import CGabriel
@testable import GabrielNet
import GabrielTestSupport
import Foundation
import Testing

/// Resets the client's connections once the server has accepted one, on a thread of its
/// own: the cooperative pool can be too busy with other tests to do it in time.
func resetOnceOnTheWire(_ server: Server, _ raw: OpaquePointer) {
    nonisolated(unsafe) let raw = raw
    Thread.detachNewThread {
        let deadline = Date().addingTimeInterval(20)
        while server.connections == 0 && Date() < deadline { usleep(5_000) }
        usleep(100_000)
        gab_client_reset_connections(raw)
    }
}

@Suite struct NetworkWatchTests {
    typealias Snapshot = NetworkWatch.Snapshot
    let wifi = Snapshot(satisfied: true, interfaces: ["en0", "pdp_ip0"], gateways: ["192.168.1.1"])
    let cellular = Snapshot(satisfied: true, interfaces: ["pdp_ip0"], gateways: ["10.0.0.1"])
    let none = Snapshot(satisfied: false, interfaces: [], gateways: [])

    @Test func leavingWiFiForCellularLosesTheConnections() {
        #expect(NetworkWatch.connectionsLost(from: wifi, to: cellular))
    }

    @Test func losingEveryNetworkLosesTheConnections() {
        #expect(NetworkWatch.connectionsLost(from: wifi, to: none))
        #expect(NetworkWatch.connectionsLost(from: cellular, to: none))
    }

    @Test func anotherWiFiNetworkOnTheSameInterfaceLosesTheConnections() {
        var other = wifi
        other.gateways = ["10.10.0.1"]
        #expect(NetworkWatch.connectionsLost(from: wifi, to: other))
    }

    @Test func joiningWiFiKeepsTheCellularConnections() {
        let both = Snapshot(satisfied: true, interfaces: ["en0", "pdp_ip0"], gateways: ["192.168.1.1"])
        #expect(!NetworkWatch.connectionsLost(from: cellular, to: both))
    }

    @Test func aVPNOnTopKeepsTheConnectionsAndItsEndLosesThem() {
        let vpn = Snapshot(satisfied: true, interfaces: ["utun3", "en0"], gateways: [])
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
        let raw = try #require(api.raw)
        resetOnceOnTheWire(server, raw)
        let start = Date()
        let response = try await api.get("delay/2000")
        #expect(response.isSuccess)
        #expect(server.connections == 2)
        #expect(Date().timeIntervalSince(start) < 8)
    }

    @Test func aPOSTInFlightWhenTheNetworkIsGoneThrowsReceive() async throws {
        let server = Server()
        let api = Gabriel(baseURL: server.url("/"))
        let raw = try #require(api.raw)
        resetOnceOnTheWire(server, raw)
        await #expect { try await api.post("delay/2000") } throws: {
            ($0 as? Gabriel.Error)?.kind == .receive && ($0 as? Gabriel.Error)?.message == "the network changed"
        }
    }
}
