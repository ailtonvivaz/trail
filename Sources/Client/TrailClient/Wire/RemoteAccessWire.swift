import Foundation
import TrailAPITypes

/// Wires that predate remote access (test fakes) answer that they lack it.
extension TrailClientWire {
    func remoteAccess(asApprover _: Bool) async throws -> TrailRemoteAccessStatus { throw remoteAccessUnavailable() }
    func changeRemoteAccess(enabled _: Bool) async throws -> TrailRemoteAccessStatus {
        throw remoteAccessUnavailable()
    }
    func startRemotePairingSession(kind _: TrailRemotePairingSecretKind) async throws -> TrailRemotePairingSession {
        throw remoteAccessUnavailable()
    }
    func decideRemotePairing(requestID _: String, allow _: Bool, code _: String?) async throws -> TrailRemoteAccessStatus {
        throw remoteAccessUnavailable()
    }
    func markRemotePairingShown(requestID _: String) async throws -> TrailRemoteAccessStatus {
        throw remoteAccessUnavailable()
    }
    func resumeNearbyPairing() async throws -> TrailRemoteAccessStatus { throw remoteAccessUnavailable() }
    func revokeRemoteClient(clientID _: String) async throws -> TrailRemoteAccessStatus {
        throw remoteAccessUnavailable()
    }

}

extension OpenAPIWireClient {
    func remoteAccess(asApprover: Bool) async throws -> TrailRemoteAccessStatus {
        do {
            switch try await api.getRemoteAccess(
                // Only an approver says so.
                query: .init(approver: asApprover ? true : nil),
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try remoteAccessStatus(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func changeRemoteAccess(enabled: Bool) async throws -> TrailRemoteAccessStatus {
        do {
            switch try await api.changeRemoteAccess(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(enabled: enabled))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try remoteAccessStatus(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func startRemotePairingSession(kind: TrailRemotePairingSecretKind) async throws -> TrailRemotePairingSession {
        do {
            // Always send a JSON object: Hummingbird wraps empty POST bodies as a zero-byte
            // `HTTPBody`, which `swift-openapi-runtime`'s `getOptionalRequestBodyAsJSON` rejects
            // with `invalid_argument`.
            let bodyKind: Components.Schemas.RemotePairingSecretKind = kind == .link ? .link : .qr
            switch try await api.startRemotePairingSession(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(kind: bodyKind))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return Self.pairingSession(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func decideRemotePairing(requestID: String, allow: Bool, code: String?) async throws -> TrailRemoteAccessStatus {
        do {
            switch try await api.decideRemotePairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(requestId: requestID, decision: allow ? .allow : .refuse, code: code))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try remoteAccessStatus(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func markRemotePairingShown(requestID: String) async throws -> TrailRemoteAccessStatus {
        do {
            switch try await api.markRemotePairingShown(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(requestId: requestID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try remoteAccessStatus(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func resumeNearbyPairing() async throws -> TrailRemoteAccessStatus {
        do {
            switch try await api.resumeNearbyPairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try remoteAccessStatus(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func revokeRemoteClient(clientID: String) async throws -> TrailRemoteAccessStatus {
        do {
            switch try await api.revokeRemoteClient(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(clientId: clientID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                return try remoteAccessStatus(try response.body.json)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    // MARK: - Mapping

    private func remoteAccessStatus(_ source: Components.Schemas.RemoteAccessStatus) throws -> TrailRemoteAccessStatus {
        try validateMetadata(GeneratedModelMapper.metadata(source.metadata))
        return Self.mapRemoteAccessStatus(source)
    }

    static func mapRemoteAccessStatus(_ source: Components.Schemas.RemoteAccessStatus) -> TrailRemoteAccessStatus {
        return TrailRemoteAccessStatus(
            enabled: source.enabled,
            listening: source.listening ?? false,
            localNetworkDenied: source.localNetworkDenied ?? false,
            port: source.port,
            addresses: source.addresses,
            daemonID: source.daemonId,
            fingerprint: source.fingerprint,
            pairingSession: source.pairingSession.map(Self.pairingSession),
            pendingRequests: source.pendingRequests.map {
                TrailRemotePairingRequest(
                    requestID: $0.requestId,
                    deviceName: $0.deviceName,
                    deviceModel: $0.deviceModel,
                    confirmationCode: $0.confirmationCode,
                    requestedAt: $0.requestedAt,
                    kind: $0.kind.flatMap { TrailRemotePairingKind(rawValue: $0.rawValue) } ?? .link,
                    origin: $0.origin,
                    shown: $0.shown ?? ($0.kind != .nearby),
                    codeVerified: $0.codeVerified ?? false
                )
            },
            clients: source.clients.map {
                TrailRemoteClient(
                    clientID: $0.clientId,
                    deviceName: $0.deviceName,
                    deviceModel: $0.deviceModel,
                    pairedAt: $0.pairedAt,
                    lastSeenAt: $0.lastSeenAt,
                    certificateExpiresAt: $0.certificateExpiresAt
                )
            },
            recentDirectPairings: (source.recentDirectPairings ?? []).map {
                TrailRemoteDirectPairing(
                    requestID: $0.requestId,
                    clientID: $0.clientId,
                    deviceName: $0.deviceName,
                    deviceModel: $0.deviceModel,
                    origin: $0.origin,
                    pairedAt: $0.pairedAt
                )
            },
            nearbyPairing: source.nearbyPairing.map {
                TrailRemoteNearbyPairingState(
                    accepting: $0.accepting,
                    approverPresent: $0.approverPresent,
                    pausedUntil: $0.pausedUntil
                )
            } ?? .init()
        )
    }

    private static func pairingSession(_ source: Components.Schemas.RemotePairingSession) -> TrailRemotePairingSession {
        TrailRemotePairingSession(
            sessionID: source.sessionId,
            expiresAt: source.expiresAt,
            pairingURL: source.pairingURL,
            kind: source.kind.flatMap { TrailRemotePairingSecretKind(rawValue: $0.rawValue) } ?? .qr
        )
    }
}
