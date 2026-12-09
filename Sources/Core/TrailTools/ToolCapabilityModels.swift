import TrailRuntime

/// Stable product vocabulary for optional device and application tooling.
///
/// These identifiers describe independently discoverable capability domains. They are not
/// package, target, or plugin identifiers.
public enum ToolCapabilityID: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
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

    public static func < (lhs: ToolCapabilityID, rhs: ToolCapabilityID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum ToolCapabilityStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case ready
    case degraded
    case unavailable
}

/// Availability reported for one operation in a capability domain.
///
/// Operation identifiers stay local to their capability slice. They are deliberately strings so
/// that adding a vertical slice does not require changing this catalog's public enum.
public struct ToolOperationAvailability: Codable, Hashable, Sendable {
    public let id: String
    public let status: ToolCapabilityStatus
    public let diagnostic: SafeDiagnostic?

    public init(
        id: String,
        status: ToolCapabilityStatus,
        diagnostic: SafeDiagnostic? = nil
    ) {
        self.id = id
        self.status = status
        self.diagnostic = diagnostic
    }
}

/// Availability reported by a native provider for one capability domain.
///
/// Each vertical slice owns its operation vocabulary while the catalog remains able to describe
/// all slices without a generic executor. The initializer sorts operations for deterministic wire
/// output but deliberately does not remove duplicates: duplicate IDs are provider contract errors
/// and are rejected by `TrailToolbox` before a report can cross a wire boundary.
public struct ToolCapabilityAvailability: Codable, Hashable, Sendable {
    public let id: ToolCapabilityID
    public let status: ToolCapabilityStatus
    public let operations: [ToolOperationAvailability]
    public let diagnostic: SafeDiagnostic?

    public init(
        id: ToolCapabilityID,
        status: ToolCapabilityStatus,
        operations: [ToolOperationAvailability] = [],
        diagnostic: SafeDiagnostic? = nil
    ) {
        self.id = id
        self.status = status
        self.operations = Self.canonicalOperations(operations)
        self.diagnostic = diagnostic
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(ToolCapabilityID.self, forKey: .id),
            status: try container.decode(ToolCapabilityStatus.self, forKey: .status),
            operations: try container.decode(
                [ToolOperationAvailability].self,
                forKey: .operations
            ),
            diagnostic: try container.decodeIfPresent(SafeDiagnostic.self, forKey: .diagnostic)
        )
    }

    private static func canonicalOperations(
        _ operations: [ToolOperationAvailability]
    ) -> [ToolOperationAvailability] {
        operations.sorted { lhs, rhs in
            if lhs.id != rhs.id {
                return lhs.id < rhs.id
            }
            if lhs.status != rhs.status {
                return lhs.status.rawValue < rhs.status.rawValue
            }
            return diagnosticSortKey(lhs.diagnostic) < diagnosticSortKey(rhs.diagnostic)
        }
    }

    private static func diagnosticSortKey(_ diagnostic: SafeDiagnostic?) -> String {
        guard let diagnostic else { return "" }
        let fields = diagnostic.fields
            .sorted { lhs, rhs in
                if lhs.key != rhs.key {
                    return lhs.key < rhs.key
                }
                return lhs.value < rhs.value
            }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "&")
        return "\(diagnostic.code)\u{1F}\(diagnostic.message)\u{1F}\(fields)"
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case status
        case operations
        case diagnostic
    }
}

/// Deterministic capability snapshot bound to exactly one live Session generation.
public struct ToolCapabilityReport: Codable, Hashable, Sendable {
    public let providerID: String
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let capabilities: [ToolCapabilityAvailability]

    public init(
        providerID: String,
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        capabilities: [ToolCapabilityAvailability]
    ) {
        self.providerID = providerID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.capabilities = capabilities.sorted { lhs, rhs in lhs.id < rhs.id }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            providerID: try container.decode(String.self, forKey: .providerID),
            deviceID: try container.decode(DeviceID.self, forKey: .deviceID),
            sessionID: try container.decode(String.self, forKey: .sessionID),
            generation: try container.decode(UInt64.self, forKey: .generation),
            capabilities: try container.decode(
                [ToolCapabilityAvailability].self,
                forKey: .capabilities
            )
        )
    }

    private enum CodingKeys: String, CodingKey {
        case providerID
        case deviceID
        case sessionID
        case generation
        case capabilities
    }
}
