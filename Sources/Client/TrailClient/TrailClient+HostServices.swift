import Foundation

/// The Mac's host services: the full REST wire and the two WebSocket openers only the local daemon serves.
struct LocalHostServices: TrailHostServices {
    let wireFactory: any TrailClientWireFactory
    let logFollowOpener: any TrailClientLogFollowOpening
    let networkEventStreamOpener: any TrailClientNetworkEventStreamOpening

    init(
        wireFactory: any TrailClientWireFactory = SystemTrailClientWireFactory(),
        logFollowOpener: any TrailClientLogFollowOpening = SystemTrailClientLogFollowOpener(),
        networkEventStreamOpener: any TrailClientNetworkEventStreamOpening =
            SystemTrailClientNetworkEventStreamOpener()
    ) {
        self.wireFactory = wireFactory
        self.logFollowOpener = logFollowOpener
        self.networkEventStreamOpener = networkEventStreamOpener
    }
}

extension DaemonLifecycle: TrailClientDaemonLifecycle {}

extension TrailClient {
    /// The client of the local daemon: its lifecycle starts `traild`, and every Mac-only capability is on.
    public init(
        configuration: TrailClientConfiguration = .developmentDefault(),
        identity: TrailClientIdentity
    ) {
        self.init(
            configuration: configuration,
            clientKind: identity.kind,
            clientInstanceID: identity.instanceID,
            clientName: identity.name
        )
    }

    public init(
        configuration: TrailClientConfiguration = .developmentDefault(),
        clientKind: TrailClientKind = .cli,
        clientInstanceID: String = "client-\(UUID().uuidString.lowercased())",
        clientName: String? = nil,
    ) {
        self.init(
            configuration: configuration,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            lifecycle: DaemonLifecycle(configuration: configuration),
            wireFactory: SystemTrailClientWireFactory(),
            sessionHoldOpener: SystemTrailClientSessionHoldOpener(),
            clientName: clientName
        )
    }

    /// Everything injected: the seam tests use. The core operations reach the daemon through the same
    /// full wire as the Mac-only ones.
    init(
        configuration: TrailClientConfiguration,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        lifecycle: any TrailClientDaemonLifecycle,
        wireFactory: any TrailClientWireFactory,
        sessionHoldOpener: any TrailClientSessionHoldOpening,
        screenStreamOpener: any TrailClientScreenStreamOpening = SystemTrailClientScreenStreamOpener(),
        logFollowOpener: any TrailClientLogFollowOpening = SystemTrailClientLogFollowOpener(),
        networkEventStreamOpener: any TrailClientNetworkEventStreamOpening =
            SystemTrailClientNetworkEventStreamOpener(),
        clientName: String? = nil,
    ) {
        self.init(
            configuration: configuration,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            lifecycle: lifecycle,
            coreWireFactory: HostBackedCoreWireFactory(host: wireFactory),
            sessionHoldOpener: sessionHoldOpener,
            screenStreamOpener: screenStreamOpener,
            hostServices: LocalHostServices(
                wireFactory: wireFactory,
                logFollowOpener: logFollowOpener,
                networkEventStreamOpener: networkEventStreamOpener
            ),
            clientName: clientName
        )
    }

    /// The host services of this client, or `capability_unavailable` when it reaches a remote daemon.
    func requireHostServices() throws -> LocalHostServices {
        guard let local = hostServices as? LocalHostServices else {
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "This client reaches a remote daemon, which does not carry this operation.",
                details: [.init(key: "reason", value: "unsupported_on_remote_client")]
            )
        }
        return local
    }

    /// Like `withEnsuredEndpoint`, for an operation that needs the host services: fails before touching
    /// the daemon when there are none.
    func withEnsuredHostEndpoint<Result: Sendable>(
        operation: @Sendable (LocalHostServices, DaemonEndpoint) async throws -> Result,
    ) async throws -> Result {
        let host = try requireHostServices()
        return try await withEnsuredEndpoint { endpoint in
            try await operation(host, endpoint)
        }
    }

    /// Like `withExistingEndpoint`, for an operation that needs the host services.
    func withExistingHostEndpoint<Result: Sendable>(
        operation: @Sendable (LocalHostServices, DaemonEndpoint) async throws -> Result,
    ) async throws -> Result? {
        let host = try requireHostServices()
        return try await withExistingEndpoint { endpoint in
            try await operation(host, endpoint)
        }
    }

    /// Domain-extension seam for the Mac-only operations: the ready endpoint's full wire, with the
    /// authenticated retry of `withEnsuredEndpoint`.
    func withEnsuredHostWire<Result: Sendable>(
        operation: @Sendable (any TrailClientWire) async throws -> Result,
    ) async throws -> Result {
        try await withEnsuredHostEndpoint { host, endpoint in
            let wire = TrailClientTiming.shared.measureSynchronously(
                TrailClientTiming.PhaseName.makeClient
            ) {
                host.wireFactory.makeClient(for: endpoint)
            }
            return try await operation(wire)
        }
    }
}

protocol TrailClientLogFollowOpening: Sendable {
    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        source: LogSource?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LogFollow
}

struct SystemTrailClientLogFollowOpener: TrailClientLogFollowOpening {
    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        source: LogSource?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LogFollow {
        try await LogFollowProtocol.open(
            endpoint: endpoint,
            deviceID: deviceID,
            scope: scope,
            applicationID: applicationID,
            source: source,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }
}

protocol TrailClientNetworkEventStreamOpening: Sendable {
    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        trafficID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> NetworkEventStream
}

struct SystemTrailClientNetworkEventStreamOpener: TrailClientNetworkEventStreamOpening {
    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        trafficID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> NetworkEventStream {
        try await NetworkEventStreamProtocol.open(
            endpoint: endpoint,
            deviceID: deviceID,
            trafficID: trafficID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }
}
