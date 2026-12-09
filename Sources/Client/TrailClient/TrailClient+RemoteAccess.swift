import Foundation
import TrailLogging

/// Trail Remote's access to this Mac, as every surface reads and changes it.
///
/// The same calls back the CLI, the MCP and the Desktop's Settings, so they cannot drift. They
/// work on the loopback listener only: a paired iPhone never reaches them.
public extension TrailClient {
    /// `asApprover` says the caller is a UI that can answer pairing requests (the Desktop): the
    /// daemon accepts nearby pairing requests for the ten seconds after such a read, so the
    /// Desktop keeps reading (every few seconds) while it can approve.
    func remoteAccess(asApprover: Bool = false) async throws -> TrailRemoteAccessStatus {
        try await withEnsuredHostWire { wire in try await wire.remoteAccess(asApprover: asApprover) }
    }

    /// Turns the remote listener on or off. Off by default; the choice survives a restart.
    @discardableResult
    func setRemoteAccess(enabled: Bool) async throws -> TrailRemoteAccessStatus {
        try await withEnsuredHostWire { wire in try await wire.changeRemoteAccess(enabled: enabled) }
    }

    /// Opens a pairing window (120 s). `.qr` (default): its URL is what the QR shows, and a device
    /// that scans it pairs directly. `.link`: the URL "Copy Link" copies, issued
    /// at the click and never in the status; a device that uses it waits for the code and the
    /// person's approval.
    func startRemotePairing(kind: TrailRemotePairingSecretKind = .qr) async throws -> TrailRemotePairingSession {
        if kind == .qr {
            return try await withEnsuredHostWire { wire in try await wire.startRemotePairingSession(kind: .qr) }
        }
        return try await withEnsuredHostWire { wire in try await wire.startRemotePairingSession(kind: kind) }
    }

    /// Allows or refuses an iPhone or iPad waiting to pair. `code`, when sent,
    /// must be the six digits the device shows; a wrong one leaves the request waiting.
    @discardableResult
    func decideRemotePairing(
        requestID: String,
        allow: Bool,
        code: String? = nil
    ) async throws -> TrailRemoteAccessStatus {
        try await withEnsuredHostWire { wire in
            try await wire.decideRemotePairing(requestID: requestID, allow: allow, code: code)
        }
    }

    /// Says the approval for a pending request is in front of the person at the Mac (protocol
    /// 1.106): the device keeps its code hidden until then, and nearby pairing counts only a
    /// shown request that expires as a strike. Idempotent. Throws `protocolMismatch` on an older
    /// daemon, which never hides the code, so callers may ignore that one.
    @discardableResult
    func markRemotePairingShown(requestID: String) async throws -> TrailRemoteAccessStatus {
        try await withEnsuredHostWire { wire in try await wire.markRemotePairingShown(requestID: requestID) }
    }

    /// Lifts the pause that three refused or expired nearby requests in a row started.
    @discardableResult
    func resumeNearbyPairing() async throws -> TrailRemoteAccessStatus {
        try await withEnsuredHostWire { wire in try await wire.resumeNearbyPairing() }
    }

    /// Forgets a paired iPhone or iPad and closes its open connections.
    @discardableResult
    func revokeRemoteClient(clientID: String) async throws -> TrailRemoteAccessStatus {
        try await withEnsuredHostWire { wire in try await wire.revokeRemoteClient(clientID: clientID) }
    }
}

/// One remote access action, as the CLI's `trail remote …` and the MCP tool name them, so both
/// run the same calls.
public enum TrailRemoteAccessAction: Hashable, Sendable {
    case status
    case enable
    case disable
    /// Opens a pairing window for a link: the device that uses it still waits for
    /// the code and the person's approval. The status that comes back carries the link's URL,
    /// which the daemon never puts in its own status. A QR secret pairs without approval, so no
    /// surface but the Desktop's own QR may issue one.
    case pair
    /// Lifts the pause three refused or expired nearby requests started.
    case resumeNearby
    /// `code`: the six digits the device shows (a link or nearby request); the CLI and the MCP
    /// send it, the Desktop's click does not need to.
    case allow(requestID: String, code: String? = nil)
    case refuse(requestID: String)
    case revoke(clientID: String)
}

public extension TrailClient {
    /// Runs `action` and answers with the remote access state after it.
    func performRemoteAccess(_ action: TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus {
        switch action {
        case .status:
            return try await remoteAccess()
        case .enable:
            return try await setRemoteAccess(enabled: true)
        case .disable:
            return try await setRemoteAccess(enabled: false)
        case .pair:
            let session = try await startRemotePairing(kind: .link)
            let status = try await remoteAccess()
            return TrailRemoteAccessStatus(
                enabled: status.enabled,
                listening: status.listening,
                localNetworkDenied: status.localNetworkDenied,
                port: status.port,
                addresses: status.addresses,
                daemonID: status.daemonID,
                fingerprint: status.fingerprint,
                pairingSession: session,
                pendingRequests: status.pendingRequests,
                clients: status.clients,
                recentDirectPairings: status.recentDirectPairings,
                nearbyPairing: status.nearbyPairing
            )
        case .resumeNearby:
            return try await resumeNearbyPairing()
        case let .allow(requestID, code):
            return try await decideRemotePairing(requestID: requestID, allow: true, code: code)
        case let .refuse(requestID):
            return try await decideRemotePairing(requestID: requestID, allow: false)
        case let .revoke(clientID):
            return try await revokeRemoteClient(clientID: clientID)
        }
    }
}

extension TrailClient {
    private static let remoteAccessLogger = TrailLogger(.client, "remote-access")

    /// For a surface that prints the pending requests to a person (the CLI): marks each request
    /// that is not shown yet as shown, so the device may reveal its code, and answers `status`
    /// with those requests marked. Best effort: a request that ended meanwhile leaves the status as
    /// it was. Never for an agent's
    /// read (the MCP): an agent reading is not the person.
    public func markingPendingRequestsShown(_ status: TrailRemoteAccessStatus) async -> TrailRemoteAccessStatus {
        guard status.pendingRequests.contains(where: { !$0.shown }) else { return status }
        var shownIDs: Set<String> = []
        for request in status.pendingRequests where !request.shown {
            do {
                try await markRemotePairingShown(requestID: request.requestID)
                shownIDs.insert(request.requestID)
            } catch {
                Self.remoteAccessLogger.debug(
                    "Could not mark a pairing request shown.",
                    ["context": .public("cli_status"), "cause": .error(error)]
                )
            }
        }
        guard !shownIDs.isEmpty else { return status }
        return TrailRemoteAccessStatus(
            enabled: status.enabled,
            listening: status.listening,
            localNetworkDenied: status.localNetworkDenied,
            port: status.port,
            addresses: status.addresses,
            daemonID: status.daemonID,
            fingerprint: status.fingerprint,
            pairingSession: status.pairingSession,
            pendingRequests: status.pendingRequests.map { request in
                guard shownIDs.contains(request.requestID) else { return request }
                return TrailRemotePairingRequest(
                    requestID: request.requestID,
                    deviceName: request.deviceName,
                    deviceModel: request.deviceModel,
                    confirmationCode: request.confirmationCode,
                    requestedAt: request.requestedAt,
                    kind: request.kind,
                    origin: request.origin,
                    shown: true
                )
            },
            clients: status.clients,
            recentDirectPairings: status.recentDirectPairings,
            nearbyPairing: status.nearbyPairing
        )
    }
}
