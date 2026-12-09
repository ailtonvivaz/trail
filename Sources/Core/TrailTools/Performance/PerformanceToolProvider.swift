import TrailRuntime

public protocol PerformanceToolProvider: ToolProvider {
    func samplePerformance(
        _ request: PerformanceSampleRequest,
        for context: ToolSessionContext
    ) async throws -> PerformanceSample
}

public extension PerformanceToolProvider {
    func samplePerformance(
        _ request: PerformanceSampleRequest,
        for context: ToolSessionContext
    ) async throws -> PerformanceSample {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "The Tools provider does not implement performance sampling.",
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "deviceId", value: context.deviceID.rawValue),
                .init(key: "capability", value: ToolCapabilityID.performance.rawValue),
                .init(key: "operation", value: "sample"),
            ]
        )
    }
}

