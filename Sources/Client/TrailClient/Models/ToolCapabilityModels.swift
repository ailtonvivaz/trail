public enum ToolCapabilityID: String, Codable, Hashable, Sendable, CaseIterable {
    case logs
    case performance
    case accessibility
    case location
    case permissions
    case biometrics
    case clipboard
    case appData
    case network
    case camera
    case screenReader
    case regional
    case microphone
}

public enum ToolCapabilityStatus: String, Codable, Hashable, Sendable {
    case ready
    case degraded
    case unavailable
}

public struct ToolOperationAvailability: Codable, Hashable, Sendable {
    public let operationID: String
    public let status: ToolCapabilityStatus
    public let diagnostic: SafeDiagnostic?

    public init(
        operationID: String,
        status: ToolCapabilityStatus,
        diagnostic: SafeDiagnostic? = nil
    ) {
        self.operationID = operationID
        self.status = status
        self.diagnostic = diagnostic
    }

    private enum CodingKeys: String, CodingKey {
        case operationID = "operationId"
        case status
        case diagnostic
    }
}

public struct ToolCapabilityAvailability: Codable, Hashable, Sendable {
    public let capabilityID: ToolCapabilityID
    public let status: ToolCapabilityStatus
    public let operations: [ToolOperationAvailability]
    public let diagnostic: SafeDiagnostic?

    public init(
        capabilityID: ToolCapabilityID,
        status: ToolCapabilityStatus,
        operations: [ToolOperationAvailability],
        diagnostic: SafeDiagnostic? = nil
    ) {
        self.capabilityID = capabilityID
        self.status = status
        self.operations = operations
        self.diagnostic = diagnostic
    }

    private enum CodingKeys: String, CodingKey {
        case capabilityID = "capabilityId"
        case status
        case operations
        case diagnostic
    }
}

public struct ToolCapabilityReport: Codable, Hashable, Sendable {
    public let providerID: String
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let capabilities: [ToolCapabilityAvailability]
    public let metadata: ResponseMetadata

    public init(
        providerID: String,
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        capabilities: [ToolCapabilityAvailability],
        metadata: ResponseMetadata
    ) {
        self.providerID = providerID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.capabilities = capabilities
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case providerID = "providerId"
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation
        case capabilities
        case metadata
    }
}
