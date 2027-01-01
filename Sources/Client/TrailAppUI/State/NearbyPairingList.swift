import TrailClient

/// A saved Mac can appear only through its matching Bonjour announcement. Revocation
/// makes that match selectable again without releasing the saved ID to other announcements.
public struct NearbyPairingList<Mac: Identifiable> {
    public let unpaired: [Mac]
    public let paired: [Mac]

    public init(discovered: [Mac], saved: [(id: Mac.ID, state: HostConnectionState, match: Mac?)]) {
        var seen = Set<Mac.ID>()
        var revoked: [Mac] = []
        var paired: [Mac] = []
        for host in saved {
            guard seen.insert(host.id).inserted, let match = host.match, match.id == host.id else { continue }
            if host.state.requiresNewPairing {
                revoked.append(match)
            } else {
                paired.append(match)
            }
        }
        self.unpaired = revoked + discovered.filter { seen.insert($0.id).inserted }
        self.paired = paired
    }
}
