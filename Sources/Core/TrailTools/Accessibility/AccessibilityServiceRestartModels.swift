import TrailRuntime

/// What a provider reports after restarting the device's accessibility service: whether the service
/// answered again and how long that took.
public struct AccessibilityServiceRestartPayload: Hashable, Sendable {
    public let recovered: Bool
    public let elapsedMilliseconds: Int

    public init(recovered: Bool, elapsedMilliseconds: Int) {
        self.recovered = recovered
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

public struct AccessibilityServiceRestartResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let recovered: Bool
    public let elapsedMilliseconds: Int

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        recovered: Bool,
        elapsedMilliseconds: Int
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.recovered = recovered
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

public extension AccessibilityToolProvider {
    /// Only a provider whose platform has an accessibility service that can go silent offers a restart (the
    /// physical iPhone's `axauditd`); every other one answers `capability_unavailable`.
    func restartAccessibilityService(
        for context: ToolSessionContext
    ) async throws -> AccessibilityServiceRestartPayload {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "This device has no accessibility service to restart.",
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "capability", value: ToolCapabilityID.accessibility.rawValue),
                .init(key: "operation", value: "restartService"),
            ]
        )
    }
}
