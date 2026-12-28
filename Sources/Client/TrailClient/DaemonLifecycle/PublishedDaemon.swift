import Foundation

/// Replacing a daemon that predates `POST /v0/daemon/retire`.
///
/// Such a daemon cannot decide by itself whether it is idle, so the client reads what it is doing and
/// stops it only when nothing is. Work that starts between the reading and the stop can still be
/// interrupted; a reading that fails never counts as idle.
enum PublishedDaemon {
    /// The first protocol whose daemon retires itself when idle.
    static let firstWithRetirement = TrailProtocolVersion(major: 0, minor: 7)

    /// The daemon's own passive readings. Its other owners stand for work: a device in use, a microphone.
    private static let passiveReaders: Set<String> = ["traild-observations", "traild-crash-capture"]

    /// A recording, a Scenario, a stream and a trip each hold a Session for the client that asked; a
    /// platform download holds none.
    static func isIdle(sessions: [SessionSnapshot], setup: TrailPlatformSetupSnapshot) -> Bool {
        let installing = setup.platforms.contains { $0.job.map { $0.outcome == nil } ?? false }
        return !installing && sessions.allSatisfy { session in
            session.claims.isEmpty && session.owners.allSatisfy { owner in
                owner.clientKind == .daemon && passiveReaders.contains(owner.clientInstanceID)
            }
        }
    }
}

extension OpenAPIWireClient {
    /// Stops the daemon only if it is idle. The daemon decides and closes admission in one step; for one
    /// that predates that request, the client reads its activity first.
    func retireIfIdle(bootID: String) async throws {
        guard requestedProtocol < PublishedDaemon.firstWithRetirement else {
            return try await retireDaemon(bootID: bootID)
        }
        let sessions = try await sessions().sessions
        let setup = try await platformSetup()
        guard PublishedDaemon.isIdle(sessions: sessions, setup: setup) else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The running Trail daemon is busy.",
                details: [.init(key: "reason", value: "daemon_busy")]
            )
        }
        let shutdown = try await shutdown()
        guard shutdown.accepted, shutdown.daemonBootID == bootID else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The registered daemon did not confirm its shutdown."
            )
        }
    }
}
