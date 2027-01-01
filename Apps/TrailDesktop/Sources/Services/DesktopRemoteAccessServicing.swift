import Foundation
import TrailClient

/// Remote access to this Mac, as Settings reads and changes it. The same action backs
/// `trail remote …` and the MCP tool, so the three cannot drift.
protocol DesktopRemoteAccessServicing: Sendable {
    func remoteAccess(_ action: TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus
    func observeRemoteAccess() async -> AsyncThrowingStream<DesktopObserved<TrailRemoteAccessStatus>, any Error>
    /// Renews the Desktop's ten-second presence and supplies codes for local presentation.
    func remoteAccessAsApprover() async throws -> TrailRemoteAccessStatus
    /// Opens a pairing window for `kind`: `.link` is issued at "Copy Link" and never shows in the
    /// status.
    func startRemotePairing(kind: TrailRemotePairingSecretKind) async throws -> TrailRemotePairingSession
    /// `code` is the six digits the request showed, when the decision comes from a notice that
    /// displayed them.
    func decideRemotePairing(requestID: String, allow: Bool, code: String?) async throws -> TrailRemoteAccessStatus
    /// Says the approval for a pending request is in front of the person at the Mac, so the device
    /// may show its code.
    func markRemotePairingShown(requestID: String) async throws -> TrailRemoteAccessStatus
    func resumeNearbyPairing() async throws -> TrailRemoteAccessStatus
}

extension TrailDesktopService: DesktopRemoteAccessServicing {
    func observeRemoteAccess() async -> AsyncThrowingStream<DesktopObserved<TrailRemoteAccessStatus>, any Error> {
        Self.desktopObservation(client.observe(.remoteAccess), topic: "remoteAccess") { $0 }
    }

    func remoteAccess(_ action: TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus {
        try await client.performRemoteAccess(action)
    }

    func remoteAccessAsApprover() async throws -> TrailRemoteAccessStatus {
        try await client.remoteAccess(asApprover: true)
    }

    func startRemotePairing(kind: TrailRemotePairingSecretKind) async throws -> TrailRemotePairingSession {
        try await client.startRemotePairing(kind: kind)
    }

    func decideRemotePairing(requestID: String, allow: Bool, code: String?) async throws -> TrailRemoteAccessStatus {
        try await client.decideRemotePairing(requestID: requestID, allow: allow, code: code)
    }

    func markRemotePairingShown(requestID: String) async throws -> TrailRemoteAccessStatus {
        try await client.markRemotePairingShown(requestID: requestID)
    }

    func resumeNearbyPairing() async throws -> TrailRemoteAccessStatus {
        try await client.resumeNearbyPairing()
    }
}
