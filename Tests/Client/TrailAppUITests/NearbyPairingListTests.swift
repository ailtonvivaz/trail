import Testing
import TrailAppUI
import TrailClient

@Suite("Nearby pairing list")
struct NearbyPairingListTests {
    private struct Mac: Identifiable, Equatable {
        let id: String
        let name: String
    }

    @Test("Only revocation moves a matching saved Mac back to the pairing choices", arguments: [
        (HostConnectionState.revoked, true),
        (HostConnectionState.incompatible(daemon: nil), false),
        (HostConnectionState.unreachable(TrailClientError(code: .daemonUnavailable, message: "Offline")), false),
        (HostConnectionState.connecting, false),
        (HostConnectionState.connected(protocolVersion: .current), false),
    ])
    func savedMac(state: HostConnectionState, canPair: Bool) {
        let mac = Mac(id: "a", name: "Studio")
        let other = Mac(id: "a", name: "Other")
        let list = NearbyPairingList(discovered: [other, mac], saved: [(mac.id, state, mac)])

        #expect(list.unpaired == (canPair ? [mac] : []))
        #expect(list.paired == (canPair ? [] : [mac]))
    }

    @Test("An unmatched announcement for a revoked ID cannot appear as a new Mac")
    func unmatchedRevokedMac() {
        let other = Mac(id: "a", name: "Other")
        let newMac = Mac(id: "b", name: "Laptop")
        let list = NearbyPairingList(discovered: [other, newMac, newMac], saved: [(other.id, .revoked, nil)])

        #expect(list.unpaired == [newMac])
        #expect(list.paired == [])
    }
}
