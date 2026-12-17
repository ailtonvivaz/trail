import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI network sharing")
struct TrailNetworkSharingCommandTests {
    @Test("Each subcommand makes its change", arguments: [
        ([], nil),
        (["status"], nil),
        (["enable"], .enabled(true)),
        (["disable"], .enabled(false)),
        (["add-domain", "example.com"], .addDomain("example.com")),
        (["remove-domain", "example.com"], .removeDomain("example.com")),
        (["remove-device", "share-1"], .removeDevice(id: "share-1")),
    ] as [([String], TrailNetworkSharingChange?)])
    func changes(arguments: [String], change: TrailNetworkSharingChange?) async throws {
        let backend = Backend()
        try await TrailCommand.execute(arguments: ["network-sharing"] + arguments, environment: backend.environment())
        #expect(backend.changes == [change].compactMap(\.self))
        #expect(backend.output.contains("Network sharing: on, at 192.0.2.1 port 7412"))
    }

    @Test("Status lists the domains and each device with its use, without control characters in its name")
    func statusText() {
        #expect(NetworkSharingText.describe(Backend.status) == """
        Network sharing: on, at 192.0.2.1 port 7412
        Domains: example.com
        Devices:
          share-1  Ada[31m, 192.0.2.20, in use
          share-2  Android device, last used 2027-01-15T08:00:00Z
          share-3  iPad, its Wi-Fi settings do not use this Mac yet
          share-4  iPhone, set up with an address this Mac no longer has, add it again
        """)
    }

    @Test("Adding a device shows the QR code and the one-time link")
    func addDevice() async throws {
        let backend = Backend()
        try await TrailCommand.execute(arguments: ["network-sharing", "add-device"], environment: backend.environment())
        #expect(backend.output.contains("▀"))
        #expect(backend.output.contains("Link: http://192.0.2.1:7412/add/token"))
    }
}

private final class Backend: Sendable {
    private let state = Mutex((changes: [TrailNetworkSharingChange](), output: ""))

    var changes: [TrailNetworkSharingChange] { state.withLock { $0.changes } }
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
            networkSharing: { Self.status },
            changeNetworkSharing: { change in
                self.state.withLock { $0.changes.append(change) }
                return Self.status
            },
            startNetworkSharingInvitation: {
                .init(url: "http://192.0.2.1:7412/add/token", expiresAt: Date(timeIntervalSinceNow: 90))
            },
            openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            waitForInterrupt: {},
            writeStandardOutput: { value in self.state.withLock { $0.output += value } },
            writeStandardError: { _ in }
        )
    }

    static let status: TrailNetworkSharingStatus = {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        return .init(
            enabled: true, listening: true, port: 7412, addresses: ["192.0.2.1"], domains: ["example.com"],
            devices: [
                .init(
                    id: "share-1", name: "Ada\u{1B}[31m", kind: .iphone, ipAddress: "192.0.2.20", addedAt: date,
                    lastUsedAt: date, inUse: true
                ),
                .init(id: "share-2", name: nil, kind: .android, addedAt: date, lastUsedAt: date),
                .init(id: "share-3", name: nil, kind: .ipad, addedAt: date),
                .init(id: "share-4", name: nil, kind: .iphone, addedAt: date, lastUsedAt: date, addressChanged: true),
            ]
        )
    }()
}
