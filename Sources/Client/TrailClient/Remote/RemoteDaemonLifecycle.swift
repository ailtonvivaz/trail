import Foundation
#if canImport(Security)

/// The daemon on another Mac, reached through its remote listener. Nothing is started or
/// stopped here: the Mac runs it. `ensure` reads the daemon's health once to learn its boot and
/// protocol, and again after the daemon restarts (an `unauthenticated` answer resets it).
actor RemoteDaemonLifecycle: TrailClientDaemonLifecycle {
    let remote: TrailRemoteEndpoint
    private let transport: DaemonTransport
    private var loaded: LoadedDaemonState?

    init(remote: TrailRemoteEndpoint) {
        self.remote = remote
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
        let probe = try endpoint(daemonBootID: "", protocolVersion: .current)
        // The health answer carries the daemon's protocol; any other than this client's fails here.
        let health = try await CoreOpenAPIWire(endpoint: probe).health()
        let endpoint = try endpoint(daemonBootID: health.daemonBootID, protocolVersion: .current)
        let state = LoadedDaemonState(
            registry: ClientDaemonRegistry(
                schemaVersion: ClientDaemonRegistry.currentSchemaVersion,
                protocolVersion: .current,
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

    /// The endpoint for pairing: an unpaired device may not read the daemon's health, so it
    /// speaks this client's protocol and learns the boot later.
    func pairingEndpoint() throws -> DaemonEndpoint {
        try endpoint(daemonBootID: "", protocolVersion: .current)
    }

    private func endpoint(daemonBootID: String, protocolVersion: TrailProtocolVersion) throws -> DaemonEndpoint {
        guard let baseURL = remote.baseURL else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The Mac's address is invalid.",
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

public extension TrailClient {
    /// A client of the Trail daemon on another Mac, through its remote listener (Trail Remote).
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

    /// Step 1 of nearby pairing: asks the Mac to pair this device with no secret.
    /// The answer carries the Mac's commitment to its nonce; the caller keeps it, then reveals its
    /// own nonce (`revealNearbyPairing`) and checks the Mac's against the commitment.
    func submitNearbyPairing(
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data
    ) async throws -> TrailNearbyPairingTicket {
        try await withRemotePairingWire { wire in
            try await wire.submitNearbyPairing(
                deviceName: deviceName,
                deviceModel: deviceModel,
                signingRequestDER: signingRequestDER
            )
        }
    }

    /// Step 2 of nearby pairing: sends this device's nonce (32 bytes) and gets the Mac's back.
    /// One reveal per request.
    func revealNearbyPairing(requestID: String, deviceNonce: Data) async throws -> Data {
        try await withRemotePairingWire { wire in
            try await wire.revealNearbyPairing(requestID: requestID, deviceNonce: deviceNonce)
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
