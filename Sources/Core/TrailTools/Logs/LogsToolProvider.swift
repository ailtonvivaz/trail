import TrailRuntime

/// Typed native implementation of finite log reads for one device namespace.
///
/// This is deliberately separate from generic capability discovery: callers receive a concrete
/// request and concrete payload, and providers cannot accept arbitrary operation names or values.
public protocol LogsToolProvider: ToolProvider {
    func readLogBackfill(
        _ request: LogBackfillRequest,
        for context: ToolSessionContext
    ) async throws -> LogBackfillProviderPayload

    func followLogs(
        _ request: LogFollowRequest,
        for context: ToolSessionContext
    ) async throws -> LogFollowProviderSubscription
}

public extension LogsToolProvider {
    func followLogs(
        _ request: LogFollowRequest,
        for context: ToolSessionContext
    ) async throws -> LogFollowProviderSubscription {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "The Tool provider does not implement log follow.",
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "capability", value: ToolCapabilityID.logs.rawValue),
                .init(key: "operation", value: "follow"),
                .init(key: "deviceId", value: context.deviceID.rawValue),
            ]
        )
    }
}
