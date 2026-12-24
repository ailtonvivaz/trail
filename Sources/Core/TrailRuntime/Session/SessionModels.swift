import Foundation

public struct GenerationToken: Codable, Sendable, Hashable {
    public let daemonBootID: String
    public let deviceID: DeviceID
    public let bootIdentity: String
    public let ordinal: UInt64
    public let sessionID: String

    public init(
        daemonBootID: String,
        deviceID: DeviceID,
        bootIdentity: String,
        ordinal: UInt64,
        sessionID: String
    ) {
        self.daemonBootID = daemonBootID
        self.deviceID = deviceID
        self.bootIdentity = bootIdentity
        self.ordinal = ordinal
        self.sessionID = sessionID
    }
}

/// What a finite operation does to the device, which says whether it may run twice.
public enum SessionOperationKind: Sendable {
    /// Only reads the device (the screen, its apps, a setting) or waits on it: running it again
    /// changes nothing.
    case read
    /// May change the device: never repeated by the runtime.
    case change
}

public enum SessionClientKind: String, Codable, Sendable, CaseIterable {
    case cli
    case desktop
    case mcp
    /// Trail Mobile on iPhone or iPad, through the remote listener.
    case remote
    case test
    case unknown
    /// An owner the daemon opens for itself (observation reads and signal relays, crash capture).
    /// Never accepted from the wire; never shown as someone using the device.
    case daemon

    /// Whether an owner of this kind is a client someone runs (CLI, MCP, another Desktop), as
    /// opposed to the daemon's own work or a test.
    public var isPresence: Bool {
        switch self {
        case .cli, .desktop, .mcp, .remote: true
        case .test, .unknown, .daemon: false
        }
    }

    /// Whether an owner of this kind only reads a physical device the person asked to use: the
    /// daemon's own work, and the apps, where using a device is an explicit gesture. It may read
    /// through a Session someone else opened, but never opens one and never keeps one from
    /// retiring. A CLI or MCP command names its device, so it opens it.
    public var opensOnlyUsedDevices: Bool {
        switch self {
        case .desktop, .remote, .daemon: true
        case .cli, .mcp, .test, .unknown: false
        }
    }

    /// Whether an owner of this kind participates in single-agent exclusive device control.
    /// Desktop and Mobile represent the same human and never reserve exclusive agent control.
    public var isAgentControlClient: Bool {
        switch self {
        case .cli, .mcp: true
        case .desktop, .remote, .test, .unknown, .daemon: false
        }
    }
}

/// A client's display name as the daemon keeps it: data, never localized ("Claude Code").
public enum SessionClientName {
    /// At most this many UTF-8 bytes are kept.
    public static let maximumBytes = 64

    /// Drops control characters, trims and cuts to `maximumBytes` on a character boundary; nil when
    /// nothing is left.
    public static func sanitized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        for character in cleaned {
            guard result.utf8.count + String(character).utf8.count <= maximumBytes else { break }
            result.append(character)
        }
        return result.isEmpty ? nil : result
    }
}

public struct SessionOwnerRequest: Codable, Sendable, Hashable {
    public let clientKind: SessionClientKind
    public let clientInstanceID: String
    public let operation: String
    public let correlationID: String
    /// The client's display name (`X-Trail-Client-Name`), sanitized; nil when it sent none.
    public let clientName: String?

    public init(
        clientKind: SessionClientKind,
        clientInstanceID: String,
        operation: String,
        correlationID: String,
        clientName: String? = nil
    ) throws {
        guard !clientInstanceID.isEmpty, !operation.isEmpty, !correlationID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Session owner fields must not be empty."
            )
        }
        self.clientKind = clientKind
        self.clientInstanceID = clientInstanceID
        self.operation = operation
        self.correlationID = correlationID
        self.clientName = SessionClientName.sanitized(clientName)
    }
}

public struct SessionOwnerSnapshot: Codable, Sendable, Hashable {
    public let ownerID: String
    public let clientKind: SessionClientKind
    public let clientInstanceID: String
    public let operation: String
    public let correlationID: String
    public let acquiredMonotonicNanoseconds: UInt64
    public var clientName: String? = nil
    /// The lease this owner holds, matching its `SessionLeaseChange`s; never encoded.
    public var leaseID: String? = nil

    private enum CodingKeys: String, CodingKey {
        case ownerID, clientKind, clientInstanceID, operation, correlationID, acquiredMonotonicNanoseconds, clientName
    }
}

public enum SessionClaimKind: String, Codable, Sendable, CaseIterable {
    case runnerMaintenance
    case interactiveInput
    /// A Scenario Run: while it is held, only its own lease changes the device; every other lease
    /// still reads it.
    case scenarioRun
}

public struct SessionClaimSnapshot: Codable, Sendable, Hashable {
    public let claimID: String
    public let kind: SessionClaimKind
    public let ownerID: String
}

public enum SessionLifecycleState: String, Codable, Sendable, CaseIterable {
    case creating
    case ready
    case retiring
    case quarantined
}

public enum SessionHealth: String, Codable, Sendable, CaseIterable {
    case healthy
    case degraded
    case failed
    case unknown
}

public struct SessionSnapshot: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let daemonBootID: String
    public let generation: UInt64
    public let bootIdentity: String?
    public let state: SessionLifecycleState
    public let readiness: SessionReadiness
    public let owners: [SessionOwnerSnapshot]
    public let claims: [SessionClaimSnapshot]
    public let refcount: Int
    public let health: SessionHealth
    public let createdMonotonicNanoseconds: UInt64
    public let idleSinceMonotonicNanoseconds: UInt64?
    public let lastFailure: TrailErrorCode?
    public let staleReleaseCount: UInt64
    /// Passive companions of the device's generations (`sessionGenerations`), not leases: they do
    /// not count in `refcount` and do not keep the Session alive.
    public var passiveCompanions: Int = 0
}

public struct SessionPingReceipt: Codable, Sendable, Hashable {
    public let sessionID: String
    public let generation: UInt64
    public let roundTripNanoseconds: UInt64
}

public struct SessionMutationReceipt: Codable, Sendable, Hashable {
    public let sessionID: String
    public let generation: UInt64
    public let sequence: UInt64
    public let label: String
    public let committed: Bool
}

public struct CleanupFailure: Codable, Sendable, Hashable {
    public let resource: String
    public let code: TrailErrorCode
    public let message: String

    public init(resource: String, code: TrailErrorCode, message: String) {
        self.resource = resource
        self.code = code
        self.message = message
    }
}

public struct SessionTeardownReport: Codable, Sendable, Hashable {
    public let resourceAbsenceProven: Bool
    public let failures: [CleanupFailure]

    public init(resourceAbsenceProven: Bool, failures: [CleanupFailure] = []) {
        self.resourceAbsenceProven = resourceAbsenceProven
        self.failures = failures
    }
}

public enum SessionPingScope: Sendable, Hashable {
    /// Full functional round-trip, including a Runner the adapter starts on demand.
    case functional
    /// The lease fence only: host substrate plus an already-live Runner. Never starts a Runner.
    case lease
}

public struct SessionSetupFailure: Error, Sendable, Hashable {
    public let error: TrailError
    public let resourceAbsenceProven: Bool

    public init(error: TrailError, resourceAbsenceProven: Bool) {
        self.error = error
        self.resourceAbsenceProven = resourceAbsenceProven
    }
}

public struct RuntimeShutdownReport: Sendable, Hashable {
    public let cleanupFailures: [CleanupFailure]

    public init(cleanupFailures: [CleanupFailure]) {
        self.cleanupFailures = cleanupFailures
    }
}
