import Foundation
import TrailClient
import TrailRemotePairing

/// What the computer's pairing QR carries:
/// `https://gettrail.dev/pair#v=1&id&fp&h&p&s&k&n` (`RemoteAccessService.pairingURL` on the daemon;
/// every field in the fragment, so the secret never reaches a server) or the older
/// `trail://pair?v=1&…` (`TrailPairingLinkFormat`).
struct PairingLink: Equatable, Sendable {
    let daemonID: String
    /// SHA-256 of the daemon's authority certificate: the TLS pin.
    let fingerprint: String
    /// The computer's local network addresses, in the order advertised.
    let hosts: [String]
    let port: Int
    let sessionID: String
    /// One-time; never stored or logged.
    let secret: String
    let macName: String

    init?(_ url: URL) {
        guard let items = TrailPairingLinkFormat.items(from: url) else { return nil }
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        let interfaces = TrailRemoteLocalNetwork.interfaceAddresses()
        guard value("v") == "1",
              let daemonID = value("id"),
              let fingerprint = value("fp"), fingerprint.count == 64,
              let hosts = value("h")?.split(separator: ",").map(String.init)
                .filter({ Self.isLocalNetwork($0, interfaces: interfaces) }),
              !hosts.isEmpty,
              let port = value("p").flatMap(Int.init), (1 ... 65_535).contains(port),
              let sessionID = value("s"),
              let secret = value("k")
        else { return nil }
        self.daemonID = daemonID
        self.fingerprint = fingerprint.lowercased()
        self.hosts = hosts
        self.port = port
        self.sessionID = sessionID
        self.secret = secret
        macName = String((value("n") ?? String(localized: "presence.kind.desktop")).prefix(64))
    }

    /// Only addresses on the local network: a link must never point the app at the internet. An
    /// IPv4 counts when it is private or link-local, or sits in the subnet of the device's own
    /// Wi-Fi (a network numbered from a public range, `TrailRemoteLocalNetwork`).
    static func isLocalNetwork(
        _ host: String,
        interfaces: [TrailRemoteLocalNetwork.InterfaceAddress] = TrailRemoteLocalNetwork.interfaceAddresses()
    ) -> Bool {
        let lowered = host.lowercased()
        if lowered.hasSuffix(".local") { return true }
        let octets = lowered.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4, lowered.split(separator: ".").count == 4 {
            switch (octets[0], octets[1]) {
            case (169, 254): return true
            default: return TrailRemoteLocalNetwork.isLocal(lowered, interfaces: interfaces)
            }
        }
        // IPv6 link-local (fe80::/10) and unique local (fc00::/7).
        if lowered.contains(":") {
            return lowered.hasPrefix("fe8") || lowered.hasPrefix("fe9") || lowered.hasPrefix("fea")
                || lowered.hasPrefix("feb") || lowered.hasPrefix("fc") || lowered.hasPrefix("fd")
        }
        return false
    }
}
