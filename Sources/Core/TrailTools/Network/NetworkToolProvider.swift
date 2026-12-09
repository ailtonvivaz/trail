public protocol NetworkToolProvider: ToolProvider {
    func configureNetworkProxy(
        _ request: NetworkProxyConfiguration,
        for context: ToolSessionContext
    ) async throws -> NetworkProxyConfigurationPayload

    func clearNetworkProxy(for context: ToolSessionContext) async throws

    func probeNetworkProxy(
        _ request: NetworkProxyProbeRequest,
        for context: ToolSessionContext
    ) async throws -> NetworkProxyProbePayload
}
