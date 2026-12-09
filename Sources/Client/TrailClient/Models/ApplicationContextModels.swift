public enum ApplicationContextSurface: String, Codable, Hashable, Sendable, CaseIterable {
    case application
    case home
    case systemUI = "system-ui"
    case unknown
}

public enum ApplicationPresence: String, Codable, Hashable, Sendable, CaseIterable {
    /// On screen with focus.
    case foreground
    /// On screen without focus, beside the focused application on a split screen.
    case visible
    case obscured
    case background
    case notRunning = "not-running"
    case unknown
}

public enum ApplicationPresenceOrigin: String, Codable, Hashable, Sendable, CaseIterable {
    case observed
    case inferred
    case preserved
    case unresolved
}

public enum ApplicationContextHealth: String, Codable, Hashable, Sendable, CaseIterable {
    case starting
    case healthy
    case recovering
    case pullOnly = "pull-only"
    case stopped
}

public struct ApplicationContextRevision: Codable, Hashable, Sendable {
    public let generation: UInt64
    public let sequence: UInt64

    public init(generation: UInt64, sequence: UInt64) {
        self.generation = generation
        self.sequence = sequence
    }
}

public struct ApplicationPresenceHint: Codable, Hashable, Sendable {
    public let applicationID: String
    public let instanceID: String?
    public let revision: ApplicationContextRevision
    public let observedAtMonotonicNanoseconds: UInt64

    public init(
        applicationID: String,
        instanceID: String?,
        revision: ApplicationContextRevision,
        observedAtMonotonicNanoseconds: UInt64
    ) {
        self.applicationID = applicationID
        self.instanceID = instanceID
        self.revision = revision
        self.observedAtMonotonicNanoseconds = observedAtMonotonicNanoseconds
    }

    private enum CodingKeys: String, CodingKey {
        case instanceID = "instanceId"
        case revision, observedAtMonotonicNanoseconds
        case applicationID = "applicationId"
    }
}

public struct ApplicationPresenceSnapshot: Codable, Hashable, Sendable {
    public let targetApplicationID: String?
    public let targetApplicationInstanceID: String?
    public let presence: ApplicationPresence
    public let observedSurface: ApplicationContextSurface
    public let observedApplicationID: String?
    public let origin: ApplicationPresenceOrigin
    public let hint: ApplicationPresenceHint?
    public let revision: ApplicationContextRevision
    public let observedAtMonotonicNanoseconds: UInt64
    public let relaunched: Bool

    public init(
        targetApplicationID: String?,
        targetApplicationInstanceID: String?,
        presence: ApplicationPresence,
        observedSurface: ApplicationContextSurface,
        observedApplicationID: String?,
        origin: ApplicationPresenceOrigin,
        hint: ApplicationPresenceHint?,
        revision: ApplicationContextRevision,
        observedAtMonotonicNanoseconds: UInt64,
        relaunched: Bool
    ) {
        self.targetApplicationID = targetApplicationID
        self.targetApplicationInstanceID = targetApplicationInstanceID
        self.presence = presence
        self.observedSurface = observedSurface
        self.observedApplicationID = observedApplicationID
        self.origin = origin
        self.hint = hint
        self.revision = revision
        self.observedAtMonotonicNanoseconds = observedAtMonotonicNanoseconds
        self.relaunched = relaunched
    }

    private enum CodingKeys: String, CodingKey {
        case presence, observedSurface, origin, hint, revision
        case observedAtMonotonicNanoseconds, relaunched
        case targetApplicationID = "targetApplicationId"
        case targetApplicationInstanceID = "targetApplicationInstanceId"
        case observedApplicationID = "observedApplicationId"
    }
}

public struct ApplicationContextMetrics: Codable, Hashable, Sendable {
    public let eventCount: UInt64
    public let pullCount: UInt64
    public let recoveryCount: UInt64
    public let ignoredObservationCount: UInt64

    public init(
        eventCount: UInt64,
        pullCount: UInt64,
        recoveryCount: UInt64,
        ignoredObservationCount: UInt64
    ) {
        self.eventCount = eventCount
        self.pullCount = pullCount
        self.recoveryCount = recoveryCount
        self.ignoredObservationCount = ignoredObservationCount
    }
}

public struct ApplicationContextSnapshot: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let sessionGeneration: UInt64
    public let surface: ApplicationContextSurface
    public let surfaceApplicationID: String?
    /// Every application on screen, the focused one first; nil when unknown.
    public let visibleApplicationIDs: [String]?
    public let selectedApplicationID: String?
    public let applicationPresence: ApplicationPresenceSnapshot?
    public let observationGeneration: UInt64?
    public let observationSequence: UInt64?
    public let observedAtMonotonicNanoseconds: UInt64?
    public let health: ApplicationContextHealth
    public let lastFailureCode: TrailClientErrorCode?
    public let metrics: ApplicationContextMetrics
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        sessionGeneration: UInt64,
        surface: ApplicationContextSurface,
        surfaceApplicationID: String?,
        visibleApplicationIDs: [String]? = nil,
        selectedApplicationID: String?,
        applicationPresence: ApplicationPresenceSnapshot?,
        observationGeneration: UInt64?,
        observationSequence: UInt64?,
        observedAtMonotonicNanoseconds: UInt64?,
        health: ApplicationContextHealth,
        lastFailureCode: TrailClientErrorCode?,
        metrics: ApplicationContextMetrics,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.sessionGeneration = sessionGeneration
        self.surface = surface
        self.surfaceApplicationID = surfaceApplicationID
        self.visibleApplicationIDs = visibleApplicationIDs
        self.selectedApplicationID = selectedApplicationID
        self.applicationPresence = applicationPresence
        self.observationGeneration = observationGeneration
        self.observationSequence = observationSequence
        self.observedAtMonotonicNanoseconds = observedAtMonotonicNanoseconds
        self.health = health
        self.lastFailureCode = lastFailureCode
        self.metrics = metrics
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case surface, applicationPresence, observationGeneration, observationSequence
        case observedAtMonotonicNanoseconds, health, lastFailureCode, metrics, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case sessionGeneration
        case surfaceApplicationID = "surfaceApplicationId"
        case visibleApplicationIDs = "visibleApplicationIds"
        case selectedApplicationID = "selectedApplicationId"
    }
}
