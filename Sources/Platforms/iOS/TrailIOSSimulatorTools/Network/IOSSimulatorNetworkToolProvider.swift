import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: NetworkToolProvider {
    public func configureNetworkProxy(
        _ request: NetworkProxyConfiguration,
        for context: ToolSessionContext
    ) async throws -> NetworkProxyConfigurationPayload {
        try requireNetworkContext(context)
        let activation = try await hooksCoordinator.activateNetwork(
            nativeIdentifier: context.deviceID.nativeIdentifier,
            owner: HookOwnerIdentity(
                sessionID: context.sessionID,
                generation: context.generation
            ),
            host: request.host,
            port: request.port,
            trafficID: request.trafficID,
            applicationID: request.applicationID,
            caCertificatePath: request.caCertificatePath
        )
        try Task.checkCancellation()
        return NetworkProxyConfigurationPayload(
            proxy: activation.proxy,
            mechanism: "dyld-hooks",
            caInstalled: activation.caInstalled,
            requiresRelaunch: true
        )
    }

    public func clearNetworkProxy(for context: ToolSessionContext) async throws {
        try requireNetworkContext(context)
        try await hooksCoordinator.deactivateNetwork(
            nativeIdentifier: context.deviceID.nativeIdentifier,
            owner: HookOwnerIdentity(
                sessionID: context.sessionID,
                generation: context.generation
            )
        )
        try Task.checkCancellation()
    }

    public func probeNetworkProxy(
        _ request: NetworkProxyProbeRequest,
        for context: ToolSessionContext
    ) async throws -> NetworkProxyProbePayload {
        try requireNetworkContext(context)
        let probe = try await hooksCoordinator.probeNetwork(
            nativeIdentifier: context.deviceID.nativeIdentifier,
            owner: HookOwnerIdentity(
                sessionID: context.sessionID,
                generation: context.generation
            ),
            trafficID: request.trafficID,
            applicationID: request.applicationID
        )
        try Task.checkCancellation()
        return NetworkProxyProbePayload(
            verified: probe.verified,
            trafficID: probe.trafficID,
            processID: probe.processID,
            reason: probe.reason
        )
    }

    private func requireNetworkContext(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Network hooks require an iOS Simulator Session.",
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }
    }
}
