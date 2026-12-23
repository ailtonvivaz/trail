import Foundation
import HTTPTypes
import OpenAPIRuntime
import TrailRuntime

private actor DaemonRequestGuardState {
    private let bearerToken: DaemonBearerToken
    private var policy: DaemonRequestSecurityPolicy?

    init(bearerToken: DaemonBearerToken, policy: DaemonRequestSecurityPolicy? = nil) {
        self.bearerToken = bearerToken
        self.policy = policy
    }

    func configure(listeningPort: Int) throws {
        let expectedHost = "127.0.0.1:\(listeningPort)"
        if let policy {
            guard policy.expectedHost == expectedHost else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The daemon request guard was configured for a different listener.",
                    retryable: true
                )
            }
            return
        }
        policy = DaemonRequestSecurityPolicy(
            expectedHost: expectedHost,
            bearerToken: bearerToken
        )
    }

    func validate(host: String?, origin: String?, authorization: String?) throws {
        guard let policy else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "The daemon listener is not ready to accept requests.",
                retryable: true
            )
        }
        do {
            try policy.validate(
                host: host,
                origin: origin,
                authorization: authorization
            )
        } catch let rejection as DaemonRequestSecurityPolicy.Rejection {
            switch rejection {
            case .unauthenticated:
                throw TrailError(
                    code: .unauthenticated,
                    message: "Authentication is required."
                )
            case .forbiddenHost, .forbiddenOrigin:
                throw TrailError(
                    code: .forbidden,
                    message: "The request is not allowed."
                )
            }
        }
    }
}

/// The single authorization and error boundary shared by REST and WebSocket upgrades.
struct DaemonRequestGuard: ServerMiddleware {
    private static let fallbackErrorJSON = #"{"ok":false,"error":{"code":"internal","message":"The daemon could not encode its error response.","retryable":false,"correlationId":"wire-fallback","details":[],"causes":["internal"]}}"#

    private let state: DaemonRequestGuardState
    /// Set for Trail Remote's listener: the remote policy replaces the loopback token check.
    private let remotePolicy: RemoteRequestSecurityPolicy?
    private var acceptedVersions: ClosedRange<ProtocolVersion> {
        remotePolicy == nil ? DaemonWireProtocol.localVersions : DaemonWireProtocol.remoteVersions
    }
    private let correlationGenerator: any DaemonCorrelationIDGenerating
    private let logger: TrailLogger

    init(
        bearerToken: DaemonBearerToken,
        correlationGenerator: any DaemonCorrelationIDGenerating = UUIDDaemonCorrelationIDGenerator(),
        logger: TrailLogger = TrailLogger(.daemon, "request-guard")
    ) {
        state = DaemonRequestGuardState(bearerToken: bearerToken)
        remotePolicy = nil
        self.correlationGenerator = correlationGenerator
        self.logger = logger
    }

    /// The guard of Trail Remote's listener (`RemoteRequestSecurityPolicy`).
    init(
        remotePolicy: RemoteRequestSecurityPolicy,
        correlationGenerator: any DaemonCorrelationIDGenerating = UUIDDaemonCorrelationIDGenerator(),
        logger: TrailLogger = TrailLogger(.daemon, "remote-request-guard")
    ) {
        // A random token no one holds: the remote policy decides, the loopback check never runs.
        state = DaemonRequestGuardState(bearerToken: DaemonBearerToken.generate())
        self.remotePolicy = remotePolicy
        self.correlationGenerator = correlationGenerator
        self.logger = logger
    }

    init(
        policy: DaemonRequestSecurityPolicy,
        correlationGenerator: any DaemonCorrelationIDGenerating = UUIDDaemonCorrelationIDGenerator(),
        logger: TrailLogger = TrailLogger(.daemon, "request-guard")
    ) {
        state = DaemonRequestGuardState(
            bearerToken: policy.bearerToken,
            policy: policy
        )
        remotePolicy = nil
        self.correlationGenerator = correlationGenerator
        self.logger = logger
    }

    func configure(listeningPort: Int) async throws {
        guard (1...65_535).contains(listeningPort) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The daemon listener did not provide a valid loopback port.",
                retryable: true
            )
        }
        try await state.configure(listeningPort: listeningPort)
    }

    func authorize(
        host: String?,
        origin: String?,
        authorization: String?,
        requestedProtocolVersion: String?
    ) async throws -> ProtocolVersion {
        try await state.validate(
            host: host,
            origin: origin,
            authorization: authorization
        )
        return try DaemonWireProtocol.negotiate(requestedProtocolVersion, accepting: acceptedVersions)
    }

    func authorize(request: HTTPRequest) async throws -> ProtocolVersion {
        try await authorize(request: request, operationID: nil)
    }

    /// `operationID` names a REST operation; nil for a WebSocket upgrade (decided by path).
    func authorize(request: HTTPRequest, operationID: String?) async throws -> ProtocolVersion {
        if let remotePolicy {
            try remotePolicy.validate(
                origin: request.headerFields[.origin],
                operationID: operationID,
                path: request.path,
                caller: DaemonRemoteRequest.caller
            )
            return try DaemonWireProtocol.negotiate(
                request.headerFields[DaemonWireHeaders.protocolVersion],
                accepting: acceptedVersions
            )
        }
        return try await authorize(
            host: request.authority,
            origin: request.headerFields[.origin],
            authorization: request.headerFields[.authorization],
            requestedProtocolVersion: request.headerFields[DaemonWireHeaders.protocolVersion]
        )
    }

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        metadata: ServerRequestMetadata,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (
            HTTPResponse, HTTPBody?
        )
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let correlationID = correlationGenerator.makeCorrelationID()
        do {
let selectedVersion = try await authorize(request: request, operationID: operationID)
            let clientName = DaemonWireHeaders.clientName(in: request)
            return await DaemonWireRequestContext.$correlationID.withValue(correlationID) {
                await DaemonWireRequestContext.$clientName.withValue(clientName) {
                    await DaemonWireRequestContext.$selectedProtocolVersion.withValue(
                        selectedVersion
                    ) {
                        do {
                            return try await next(request, body, metadata)
                        } catch {
                            let normalized = normalizeServerError(error)
                            logger.debug(
                                "REST request failed at the daemon wire boundary",
                                [
                                    "operation": .id(operationID),
                                    "cid": .id(correlationID),
                                    "error.code": .public(normalized.code),
                                    "error.type": .type(of: error),
                                ]
                            )
                            return encodedErrorResponse(
                                normalized,
                                correlationID: correlationID,
                                protocolVersion: selectedVersion
                            )
                        }
                    }
                }
            }
        } catch {
            let normalized = normalizeServerError(error)
            logger.debug(
                "REST request rejected at the daemon wire boundary",
                [
                    "operation": .id(operationID),
                    "cid": .id(correlationID),
                    "error.code": .public(normalized.code),
                ]
            )
            return encodedErrorResponse(
                normalized,
                correlationID: correlationID,
                protocolVersion: refusalVersion(for: request)
            )
        }
    }

    /// The version a refusal answers in. A client checks the version before it reads the error, so an
    /// older Trail Remote that was forgotten must hear "unauthenticated" in the version it asked for.
    private func refusalVersion(for request: HTTPRequest) -> ProtocolVersion {
        do {
            return try DaemonWireProtocol.negotiate(
                request.headerFields[DaemonWireHeaders.protocolVersion],
                accepting: acceptedVersions
            )
        } catch {
            // The refusal itself is already logged with its code; this one only picks the header.
            logger.debug("Refusing in the daemon's own protocol version", ["error.type": .type(of: error)])
            return .current
        }
    }

    private func encodedErrorResponse(
        _ error: TrailRuntime.TrailError,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> (HTTPResponse, HTTPBody?) {
        let mapped = DaemonWireMapper.wireError(error, correlationID: correlationID)
        var headers: HTTPFields = [:]
        headers[.contentType] = "application/json"
        headers[DaemonWireHeaders.protocolVersion] = DaemonWireProtocol.text(
            for: protocolVersion
        )
        let response = HTTPResponse(
            status: .init(code: mapped.statusCode),
            headerFields: headers
        )
        do {
            return (response, HTTPBody(try JSONEncoder().encode(mapped.envelope)))
        } catch {
            logger.error(
                "Failed to encode the daemon error envelope",
                [
                    "cid": .id(correlationID),
                    "error.type": .type(of: error),
                ]
            )
            return (
                HTTPResponse(status: .internalServerError, headerFields: headers),
                HTTPBody(Self.fallbackErrorJSON)
            )
        }
    }

    private func normalizeServerError(_ error: any Error) -> TrailRuntime.TrailError {
        if let error = error as? TrailRuntime.TrailError {
            return error
        }
        if error is CancellationError {
            return TrailRuntime.TrailError(
                code: .cancelled,
                message: "The daemon operation was cancelled."
            )
        }
        if let serverError = error as? ServerError,
           serverError.operationInput == nil
        {
            return TrailRuntime.TrailError(
                code: .invalidArgument,
                message: "The request did not match the Trail protocol."
            )
        }
        return TrailRuntime.TrailError(
            code: .internal,
            message: "The daemon could not process the request.",
            causes: [.internal]
        )
    }
}
