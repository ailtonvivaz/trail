import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

/// QR codes are drawn with Core Image: off the Mac, pairing by QR answers capability_unavailable.
private let hostDrawsQRCodes = (try? PhysicalDevicePairingQRCode(payload: "trail")) != nil

@Suite("Trail CLI remote access")
struct TrailRemoteCommandTests {
    @Test("Each subcommand runs its remote access action")
    func actions() async throws {
        let cases: [([String], TrailRemoteAccessAction)] = [
            (["remote"], .status),
            (["remote", "status"], .status),
            (["remote", "enable"], .enable),
            (["remote", "disable"], .disable),
            (["remote", "pair"], .pair),
            (["remote", "resume"], .resumeNearby),
            (["remote", "allow", "r1", "--code", "123456"], .allow(requestID: "r1", code: "123456")),
            (["remote", "refuse", "r1"], .refuse(requestID: "r1")),
            (["remote", "revoke", "c1"], .revoke(clientID: "c1")),
        ]
        for (arguments, action) in cases {
            let backend = RemoteCLIBackend()
            try await TrailCommand.execute(arguments: arguments, environment: backend.environment())
            #expect(backend.actions == [action], "\(arguments)")
        }
    }

    @Test("Status lists addresses, the grouped fingerprint, devices waiting with their code and paired devices")
    func statusText() async throws {
        let backend = RemoteCLIBackend()
        try await TrailCommand.execute(arguments: ["remote", "status"], environment: backend.environment())
        #expect(backend.output.contains("Remote access: on, port 7321"))
        #expect(backend.output.contains("Addresses: 192.168.1.20"))
        #expect(backend.output.contains("Fingerprint: abcd abcd"))
        #expect(backend.output.contains("r1  Ana's iPhone (iPhone17,1)  nearby, from 192.168.1.30  code 123456"))
        #expect(backend.output.contains("c1  iPad (iPad16,3)"))
        #expect(!backend.output.contains("trail://"), "status never prints the one-time secret")
    }

    @Test("Pair opens a link window: the QR and URL of the link, with the secret warning", .enabled(if: hostDrawsQRCodes, "this host draws no QR code"))
    func pairLink() async throws {
        let backend = RemoteCLIBackend()
        try await TrailCommand.execute(arguments: ["remote", "pair"], environment: backend.environment())
        #expect(backend.output.contains("▀"))
        #expect(backend.output.contains("Pairing link: trail://pair?v=1&s=s1&k=secret"))
        #expect(backend.output.contains("holds a secret"))
        #expect(backend.output.contains("--code"))
    }

    @Test("Allow refuses without a six-digit code, before reaching the daemon")
    func allowNeedsCode() async throws {
        for arguments in [["remote", "allow", "r1"], ["remote", "allow", "r1", "--code", "12a456"], ["remote", "allow", "r1", "--code", "123"]] {
            let backend = RemoteCLIBackend()
            await #expect(throws: (any Error).self, "\(arguments)") {
                try await TrailCommand.execute(arguments: arguments, environment: backend.environment())
            }
            #expect(backend.actions.isEmpty, "\(arguments)")
        }
    }

    @Test("Status shows each request's kind and origin, QR pairings and the nearby state")
    func kindsAndNearby() async throws {
        let backend = RemoteCLIBackend()
        try await TrailCommand.execute(arguments: ["remote", "status"], environment: backend.environment())
        #expect(backend.output.contains("r1  Ana's iPhone (iPhone17,1)  nearby, from 192.168.1.30  code 123456"))
        #expect(backend.output.contains("c2  Bia's iPad (iPad16,3), from 192.168.1.31"))
        #expect(backend.output.contains("Nearby pairing: paused for"))
        #expect(backend.output.contains("trail remote resume"))
        #expect(!backend.output.contains("trail://"))
    }

    @Test("Text output drops control characters a device could put in its name")
    func printable() {
        #expect(RemoteAccessText.printable("Ana\u{1B}[31m\u{202E}") == "Ana[31m")
    }

    @Test("JSON carries the whole state")
    func json() async throws {
        let backend = RemoteCLIBackend()
        try await TrailCommand.execute(arguments: ["remote", "status", "--json"], environment: backend.environment())
        let data = try #require(backend.output.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let payload = try #require(envelope["data"] as? [String: Any])
        #expect(payload["enabled"] as? Bool == true)
        #expect(payload["port"] as? Int == 7321)
        #expect((payload["clients"] as? [Any])?.count == 1)
    }
}

private final class RemoteCLIBackend: Sendable {
    private struct State: Sendable {
        var actions: [TrailRemoteAccessAction] = []
        var output = ""
    }
    private let state = Mutex(State())

    var actions: [TrailRemoteAccessAction] { state.withLock { $0.actions } }
    var output: String { state.withLock { $0.output } }

    func environment() -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: [:],
            daemonStatus: { .stopped },
            ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            shutdownDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            devices: { throw TrailClientError(code: .internal, message: "unexpected") },
            sessions: { throw TrailClientError(code: .internal, message: "unexpected") },
            probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            remoteAccess: { action in
                self.state.withLock { $0.actions.append(action) }
                return Self.status(pairing: action == .pair, link: true)
            },
            openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            waitForInterrupt: {},
            writeStandardOutput: { value in self.state.withLock { $0.output += value } },
            writeStandardError: { _ in }
        )
    }

    private static func status(pairing: Bool, link: Bool = false) -> TrailRemoteAccessStatus {
        let now = Date()
        return TrailRemoteAccessStatus(
            enabled: true,
            listening: true,
            port: 7321,
            addresses: ["192.168.1.20"],
            daemonID: "d1",
            fingerprint: String(repeating: "abcd", count: 16),
            pairingSession: pairing
                ? TrailRemotePairingSession(
                    sessionID: "s1",
                    expiresAt: now.addingTimeInterval(120),
                    pairingURL: "trail://pair?v=1&s=s1&k=secret",
                    kind: link ? .link : .qr
                )
                : nil,
            pendingRequests: [
                TrailRemotePairingRequest(
                    requestID: "r1",
                    deviceName: "Ana's iPhone",
                    deviceModel: "iPhone17,1",
                    confirmationCode: "123456",
                    requestedAt: now,
                    kind: .nearby,
                    origin: "192.168.1.30"
                ),
            ],
            clients: [
                TrailRemoteClient(
                    clientID: "c1",
                    deviceName: "iPad",
                    deviceModel: "iPad16,3",
                    pairedAt: now,
                    lastSeenAt: nil
                ),
            ],
            recentDirectPairings: [
                TrailRemoteDirectPairing(
                    requestID: "r2",
                    clientID: "c2",
                    deviceName: "Bia's iPad",
                    deviceModel: "iPad16,3",
                    origin: "192.168.1.31",
                    pairedAt: now
                ),
            ],
            nearbyPairing: TrailRemoteNearbyPairingState(
                accepting: false,
                approverPresent: true,
                pausedUntil: now.addingTimeInterval(60)
            )
        )
    }
}
