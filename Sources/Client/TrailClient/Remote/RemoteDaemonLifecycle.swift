import Foundation
#if canImport(Security)

/// The daemon on another Mac, reached through its remote listener. Nothing is started or
/// stopped here: the Mac runs it. `ensure` reads the daemon's health once to learn its boot and
/// protocol, and `renegotiated` reads it again when the Mac refuses that protocol.
///
/// The Mac may be older than this app. This client asks in its own version; a Mac that does not
/// speak it refuses in its own, and the client goes on in that one if it is not below `minimum`.
actor RemoteDaemonLifecycle: TrailClientDaemonLifecycle {
    let remote: TrailRemoteEndpoint
    private let transport: DaemonTransport
    private let health: HealthReader
    private var loaded: LoadedDaemonState?
    /// The version the Mac answered pairing in, so each poll does not ask twice.
    private var pairingVersion = TrailProtocolVersion.current

    typealias HealthReader = @Sendable (DaemonEndpoint) async throws -> DaemonHealth

    init(
        remote: TrailRemoteEndpoint,
        health: @escaping HealthReader = { try await CoreOpenAPIWire(endpoint: $0).health() }
    ) {
        self.remote = remote
        self.health = health
        transport = DaemonTransport(endpoint: remote)
    }

    func status() async -> DaemonStatus {
        do {
            let state = try await ensure()
            return .running(RunningDaemon(
                daemonBootID: state.endpoint.daemonBootID,
                processID: 0,
                baseURL: state.endpoint.baseURL,
                protocolVersion: state.endpoint.protocolVersion
            ))
        } catch {
            return .indeterminate(String(describing: error))
        }
    }

    func existingEndpoint() async throws -> LoadedDaemonState? {
        try await ensure()
    }

    func ensure() async throws -> LoadedDaemonState {
        if let loaded { return loaded }
        let (health, version) = try await negotiated(from: .current) { version in
            try await self.health(self.endpoint(daemonBootID: "", protocolVersion: version))
        }
        let endpoint = try endpoint(daemonBootID: health.daemonBootID, protocolVersion: version)
        let state = LoadedDaemonState(
            registry: ClientDaemonRegistry(
                schemaVersion: ClientDaemonRegistry.currentSchemaVersion,
                protocolVersion: version,
                pid: 0,
                processStartIdentity: "",
                daemonBootID: health.daemonBootID,
                baseURL: endpoint.baseURL,
                canonicalHost: remote.host,
                tokenRelativePath: "",
                createdAt: Date(),
                readyAt: Date(),
                buildIdentity: nil
            ),
            endpoint: endpoint
        )
        loaded = state
        return state
    }

    func renegotiated(from refused: DaemonEndpoint) async throws -> LoadedDaemonState? {
        // Another caller may have done it already.
        if loaded?.endpoint.protocolVersion == refused.protocolVersion { loaded = nil }
        let state = try await ensure()
        return state.endpoint.protocolVersion == refused.protocolVersion ? nil : state
    }

    /// Runs one pairing request. An unpaired device may not read the daemon's health, so the
    /// request itself finds the version; the boot is learned later.
    func pairing<Result: Sendable>(
        nearby: Bool = false,
        _ operation: @Sendable (DaemonEndpoint) async throws -> Result
    ) async throws -> Result {
        // A nearby code is a single attempt. Never replay it or fall back to a
        // comparison-only exchange, even if the computer changes version mid-request.
        if nearby {
            return try await operation(endpoint(daemonBootID: "", protocolVersion: .current))
        }
        let (result, version) = try await negotiated(from: pairingVersion) { version in
            try await operation(self.endpoint(daemonBootID: "", protocolVersion: version))
        }
        pairingVersion = version
        return result
    }

    /// Runs `operation` in `version` and, when the Mac refuses it in another version this client
    /// speaks, once more in that one. A Mac refuses a version before it runs the request.
    private func negotiated<Result: Sendable>(
        from version: TrailProtocolVersion,
        _ operation: (TrailProtocolVersion) async throws -> Result
    ) async throws -> (Result, TrailProtocolVersion) {
        do {
            return (try await operation(version), version)
        } catch let error as TrailClientError {
            guard let answered = error.answeredProtocolVersion, answered != version,
                  TrailProtocolVersion.minimum ... .current ~= answered
            else { throw error }
            return (try await operation(answered), answered)
        }
    }

    private func endpoint(daemonBootID: String, protocolVersion: TrailProtocolVersion) throws -> DaemonEndpoint {
        guard let baseURL = remote.baseURL else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The computer's address is invalid.",
                details: [.init(key: "host", value: remote.host)]
            )
        }
        return DaemonEndpoint(
            baseURL: baseURL,
            canonicalHost: remote.host,
            bearerToken: "",
            daemonBootID: daemonBootID,
            processID: 0,
            protocolVersion: protocolVersion,
            transport: transport
        )
    }
}

private extension TrailClientError {
    /// The version the daemon answered in, when it was not the one asked for.
    var answeredProtocolVersion: TrailProtocolVersion? {
        guard code == .protocolMismatch else { return nil }
        return details.first { $0.key == "received" }.flatMap { TrailProtocolVersion(header: $0.value) }
    }
}

public extension TrailClient {
    /// A client of the Trail daemon on another Mac, through its remote listener (Trail Mobile).
    /// Without `clientIdentity` only pairing answers.
    init(
        remote: TrailRemoteEndpoint,
        clientInstanceID: String = "client-\(UUID().uuidString.lowercased())"
    ) {
        self.init(
            configuration: TrailClientConfiguration(
                dataDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("trail-remote", isDirectory: true)
            ),
            clientKind: .remote,
            clientInstanceID: clientInstanceID,
            lifecycle: RemoteDaemonLifecycle(remote: remote),
            coreWireFactory: SystemTrailClientCoreWireFactory(),
            sessionHoldOpener: SystemTrailClientSessionHoldOpener()
        )
    }

    /// Asks the Mac to pair this device, inside the window its QR opened. The answer's code is
    /// what this device shows; the person at the Mac allows it when theirs matches.
    func submitRemotePairing(
        sessionID: String,
        secret: String,
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data
    ) async throws -> TrailRemotePairingTicket {
        try await withRemotePairingWire { wire in
            try await wire.submitRemotePairing(
                sessionID: sessionID,
                secret: secret,
                deviceName: deviceName,
                deviceModel: deviceModel,
                signingRequestDER: signingRequestDER
            )
        }
    }

    /// Nearby pairing: asks the Mac to pair this device with no secret. `codeProof` names the proof of the
    /// code this app speaks (`TrailNearbyPairingProver.name`).
    ///
    /// Cancelling the caller does not stop the submission. The Mac shows the code as soon as it takes
    /// the request, and only the ticket can close it: the caller gets the ticket and closes the request.
    func submitNearbyPairing(
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data,
        codeProof: String
    ) async throws -> TrailNearbyPairingTicket {
        try await Task {
            try await withRemotePairingWire(nearby: true) { wire in
                try await wire.submitNearbyPairing(
                    deviceName: deviceName,
                    deviceModel: deviceModel,
                    signingRequestDER: signingRequestDER,
                    codeProof: codeProof
                )
            }
        }.value
    }

    /// Submit once, then use status to reconcile an uncertain result.
    func updateNearbyPairing(
        requestID: String,
        operation: TrailNearbyPairingOperation
    ) async throws -> TrailRemotePairingOutcome {
        try await withRemotePairingWire(nearby: true) { wire in
            try await wire.updateNearbyPairing(requestID: requestID, operation: operation)
        }
    }

    /// Where this device's pairing request stands; once allowed, its certificate.
    func readRemotePairing(requestID: String) async throws -> TrailRemotePairingOutcome {
        try await withRemotePairingWire { wire in try await wire.readRemotePairing(requestID: requestID) }
    }

    /// Asks the paired Mac for a fresh certificate for this device's key. The Mac
    /// answers only the device the connection authenticated; the caller stores the certificate
    /// and uses it from its next connection on.
    func renewRemoteClientCertificate() async throws -> TrailRemoteClientCertificate {
        try await withEnsuredWire { wire in try await wire.renewRemoteClientCertificate() }
    }
}
#endif
