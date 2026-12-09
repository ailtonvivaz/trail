import TrailRuntime

public extension TrailToolbox {
    func configureNetworkProxy(
        _ request: NetworkProxyConfiguration,
        using access: DeviceSessionAccess
    ) async throws -> NetworkProxyConfigurationResult {
        let (context, provider) = try networkProvider(using: access)
        let payload = try await provider.configureNetworkProxy(request, for: context)
        try Task.checkCancellation()
        return NetworkProxyConfigurationResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            proxy: payload.proxy,
            mechanism: payload.mechanism,
            caInstalled: payload.caInstalled,
            requiresRelaunch: payload.requiresRelaunch
        )
    }

    func clearNetworkProxy(using access: DeviceSessionAccess) async throws -> NetworkProxyClearResult {
        let (context, provider) = try networkProvider(using: access)
        try await provider.clearNetworkProxy(for: context)
        try Task.checkCancellation()
        return NetworkProxyClearResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            cleared: true
        )
    }

    func probeNetworkProxy(
        _ request: NetworkProxyProbeRequest,
        using access: DeviceSessionAccess
    ) async throws -> NetworkProxyProbeResult {
        let (context, provider) = try networkProvider(using: access)
        let payload = try await provider.probeNetworkProxy(request, for: context)
        try Task.checkCancellation()
        return NetworkProxyProbeResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            verified: payload.verified,
            trafficID: payload.trafficID,
            processID: payload.processID,
            reason: payload.reason
        )
    }

    private func networkProvider(
        using access: DeviceSessionAccess
    ) throws -> (ToolSessionContext, any NetworkToolProvider) {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let base = try provider(for: context)
        guard let network = base as? any NetworkToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement Network.",
                details: [
                    .init(key: "providerId", value: base.providerID),
                    .init(key: "capability", value: ToolCapabilityID.network.rawValue),
                ]
            )
        }
        return (context, network)
    }
}
