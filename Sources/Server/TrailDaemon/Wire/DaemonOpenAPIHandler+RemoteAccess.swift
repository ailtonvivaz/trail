import Foundation
import OpenAPIRuntime
import TrailRuntime
import TrailAPITypes

/// Trail Remote's operations: the local ones turn access on and off, pair and revoke (Desktop,
/// CLI, MCP); the remote ones let a device pair through the remote listener (nearby pairing, the
/// QR/link split and approver presence included).
extension DaemonOpenAPIHandler {
    func getRemoteAccess(
        _ input: Operations.GetRemoteAccess.Input
    ) async throws -> Operations.GetRemoteAccess.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localRemoteAccess(context)
            // A UI that can answer pairing requests says so by reading.
            if input.query.approver == true {
                await service.noteApprover()
            }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(try await service.snapshot(), context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func changeRemoteAccess(
        _ input: Operations.ChangeRemoteAccess.Input
    ) async throws -> Operations.ChangeRemoteAccess.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localRemoteAccess(context)
            guard case let .json(request) = input.body else { throw Self.invalidBody() }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(try await service.setEnabled(request.enabled), context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startRemotePairingSession(
        _ input: Operations.StartRemotePairingSession.Input
    ) async throws -> Operations.StartRemotePairingSession.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localRemoteAccess(context)
            var kind = RemotePairingCoordinator.SecretKind.qr
            if case let .json(request)? = input.body, let requested = request.kind {
                kind = requested == .link ? .link : .qr
            }
            let opened = try await service.openPairingSession(kind: kind)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.pairingSession(opened.session, url: opened.url))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func decideRemotePairing(
        _ input: Operations.DecideRemotePairing.Input
    ) async throws -> Operations.DecideRemotePairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localRemoteAccess(context)
            guard case let .json(request) = input.body else { throw Self.invalidBody() }
            let snapshot = try await service.decide(
                requestID: request.requestId,
                allow: request.decision == .allow,
                code: request.code
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(snapshot, context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func markRemotePairingShown(
        _ input: Operations.MarkRemotePairingShown.Input
    ) async throws -> Operations.MarkRemotePairingShown.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localRemoteAccess(context)
            guard case let .json(request) = input.body else { throw Self.invalidBody() }
            let snapshot = try await service.markPairingShown(requestID: request.requestId)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(snapshot, context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func revokeRemoteClient(
        _ input: Operations.RevokeRemoteClient.Input
    ) async throws -> Operations.RevokeRemoteClient.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localRemoteAccess(context)
            guard case let .json(request) = input.body else { throw Self.invalidBody() }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(try await service.revoke(clientID: request.clientId), context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func submitRemotePairing(
        _ input: Operations.SubmitRemotePairing.Input
    ) async throws -> Operations.SubmitRemotePairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try remotePairingAccess(context)
            guard case let .json(submission) = input.body,
                  let signingRequest = Data(base64Encoded: submission.signingRequest)
            else { throw Self.invalidBody() }
            let request = try await service.submitPairing(
                sessionID: submission.sessionId,
                secret: submission.secret,
                deviceName: submission.deviceName,
                deviceModel: submission.deviceModel,
                signingRequestDER: Array(signingRequest),
                origin: DaemonRemoteRequest.caller?.sourceAddress
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    requestId: request.requestID,
                    confirmationCode: request.confirmationCode,
                    kind: Self.requestKind(request.kind),
                    metadata: Self.metadata(context)
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readRemotePairing(
        _ input: Operations.ReadRemotePairing.Input
    ) async throws -> Operations.ReadRemotePairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try remotePairingAccess(context)
            guard case let .json(read) = input.body else { throw Self.invalidBody() }
            guard let request = await service.pairing.request(read.requestId) else {
                throw TrailError(
                    code: .targetNotFound,
                    message: "No pairing request has that ID.",
                    details: [.init(key: "requestId", value: read.requestId)]
                )
            }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    requestId: request.requestID,
                    state: Self.state(request.state),
                    shown: request.isShown,
                    clientId: request.clientID,
                    certificate: request.certificateDER?.base64EncodedString(),
                    metadata: Self.metadata(context)
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func submitNearbyPairing(
        _ input: Operations.SubmitNearbyPairing.Input
    ) async throws -> Operations.SubmitNearbyPairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try remotePairingAccess(context)
            guard case let .json(submission) = input.body,
                  let signingRequest = Data(base64Encoded: submission.signingRequest)
            else { throw Self.invalidBody() }
            let submitted = try await service.submitNearbyPairing(
                deviceName: submission.deviceName,
                deviceModel: submission.deviceModel,
                signingRequestDER: Array(signingRequest),
                origin: DaemonRemoteRequest.caller?.sourceAddress
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    requestId: submitted.request.requestID,
                    daemonId: submitted.daemonID,
                    macName: submitted.macName,
                    commitment: Data(submitted.request.commitment).base64EncodedString(),
                    expiresAt: submitted.request.requestedAt
                        .addingTimeInterval(RemotePairingCoordinator.nearbyRevealLifetime),
                    metadata: Self.metadata(context)
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func revealNearbyPairing(
        _ input: Operations.RevealNearbyPairing.Input
    ) async throws -> Operations.RevealNearbyPairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try remotePairingAccess(context)
            guard case let .json(reveal) = input.body,
                  let nonce = Data(base64Encoded: reveal.deviceNonce)
            else { throw Self.invalidBody() }
            let macNonce = try await service.revealNearbyPairing(
                requestID: reveal.requestId,
                deviceNonce: Array(nonce)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(macNonce: Data(macNonce).base64EncodedString(), metadata: Self.metadata(context)))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func resumeNearbyPairing(
        _ input: Operations.ResumeNearbyPairing.Input
    ) async throws -> Operations.ResumeNearbyPairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let service = try localRemoteAccess(context)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(Self.status(try await service.resumeNearbyPairing(), context: context))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func renewRemoteClientCertificate(
        _ input: Operations.RenewRemoteClientCertificate.Input
    ) async throws -> Operations.RenewRemoteClientCertificate.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            // Only the device itself renews, on the connection its certificate authenticated.
            guard let caller = DaemonRemoteRequest.caller else {
                throw TrailError(code: .forbidden, message: "A certificate is renewed on the remote listener only.")
            }
            guard let client = caller.client else {
                throw TrailError(code: .unauthenticated, message: "A paired client certificate is required.")
            }
            let renewed = try await availableRemoteAccess().renewCertificate(clientID: client.clientID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    certificate: renewed.der.base64EncodedString(),
                    expiresAt: renewed.expiresAt,
                    metadata: Self.metadata(context)
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    // MARK: - Access

    /// A local operation: only on the loopback listener.
    private func localRemoteAccess(_ context: RequestContext) throws -> RemoteAccessService {
        guard DaemonRemoteRequest.caller == nil else {
            throw TrailError(code: .forbidden, message: "This operation is not available remotely.")
        }
        return try availableRemoteAccess()
    }

    /// A pairing operation: only through the remote listener.
    private func remotePairingAccess(_ context: RequestContext) throws -> RemoteAccessService {
        guard DaemonRemoteRequest.caller != nil else {
            throw TrailError(code: .forbidden, message: "Pairing happens on the remote listener only.")
        }
        return try availableRemoteAccess()
    }

    private func availableRemoteAccess() throws -> RemoteAccessService {
        guard let remoteAccess else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Remote access is not available on this daemon.",
                details: [.init(key: "reason", value: "remote_access_unavailable")]
            )
        }
        return remoteAccess
    }

    // MARK: - Mapping

    private static func metadata(_ context: RequestContext) -> Components.Schemas.ResponseMetadata {
        DaemonWireMapper.metadata(correlationID: context.correlationID, protocolVersion: context.protocolVersion)
    }

    private static func pairingSession(
        _ session: RemotePairingCoordinator.Session,
        url: String
    ) -> Components.Schemas.RemotePairingSession {
        .init(
            sessionId: session.sessionID,
            expiresAt: session.expiresAt,
            kind: session.kind == .link ? .link : .qr,
            pairingURL: url
        )
    }

    private static func requestKind(
        _ kind: RemotePairingCoordinator.Kind
    ) -> Components.Schemas.RemotePairingRequestKind {
        switch kind {
        case .qr: .qr
        case .link: .link
        case .nearby: .nearby
        }
    }

    private static func status(
        _ snapshot: RemoteAccessSnapshot,
        context: RequestContext
    ) -> Components.Schemas.RemoteAccessStatus {
        .init(
            enabled: snapshot.enabled,
            port: snapshot.port,
            addresses: snapshot.addresses,
            daemonId: snapshot.daemonID,
            fingerprint: snapshot.fingerprint,
            listening: snapshot.listening,
            localNetworkDenied: snapshot.localNetworkDenied,
            // The status never carries a pairing window: its URL is a bearer secret (a QR's pairs a
            // device with no approval), so whoever may read the status must not learn it. The
            // caller that opened the window keeps the URL the start-session response gave it.
            pairingSession: nil,
            pendingRequests: snapshot.pendingRequests.map {
                .init(
                    requestId: $0.requestID,
                    deviceName: $0.deviceName,
                    deviceModel: $0.deviceModel,
                    confirmationCode: $0.confirmationCode,
                    requestedAt: $0.requestedAt,
                    kind: requestKind($0.kind),
                    origin: $0.origin,
                    shown: $0.isShown
                )
            },
            clients: snapshot.clients.map {
                .init(
                    clientId: $0.clientID,
                    deviceName: $0.deviceName,
                    deviceModel: $0.deviceModel,
                    pairedAt: $0.pairedAt,
                    lastSeenAt: $0.lastSeenAt,
                    certificateExpiresAt: $0.certificateExpiresAt
                )
            },
            recentDirectPairings: snapshot.recentDirectPairings.compactMap { direct in
                direct.clientID.map {
                    .init(
                        requestId: direct.requestID,
                        clientId: $0,
                        deviceName: direct.deviceName,
                        deviceModel: direct.deviceModel,
                        origin: direct.origin,
                        pairedAt: direct.stateSince
                    )
                }
            },
            nearbyPairing: .init(
                accepting: snapshot.nearbyPairing.accepting,
                approverPresent: snapshot.nearbyPairing.approverPresent,
                pausedUntil: snapshot.nearbyPairing.pausedUntil
            ),
            metadata: metadata(context)
        )
    }

    private static func state(
        _ state: RemotePairingCoordinator.State
    ) -> Components.Schemas.RemotePairingOutcome.StatePayload {
        switch state {
        case .awaitingReveal: .awaitingReveal
        case .pending: .pending
        case .allowed: .allowed
        case .refused: .refused
        case .expired: .expired
        }
    }

    private static func invalidBody() -> TrailError {
        TrailError(code: .invalidArgument, message: "The request body is not valid.")
    }
}
