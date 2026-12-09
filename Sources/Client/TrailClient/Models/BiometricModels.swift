public enum BiometricModality: String, Codable, Hashable, Sendable, CaseIterable {
    case face
    case fingerprint
    case iris
    case unknown
    case none
}

/// Why the biometric sensor is waiting: an app (or the system) asking the user to authenticate,
/// or the device's own Settings enrolling a new one (Android: the user enrolling by hand). An
/// enrollment takes touches of the finger being enrolled, never a match or a failure.
public enum BiometricPromptPurpose: String, Codable, Hashable, Sendable, CaseIterable {
    case authentication
    case enrollment
}

public struct NormalizedRect: Codable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct BiometricPromptResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let active: Bool
    public let modality: BiometricModality
    public let anchor: NormalizedRect?
    public let purpose: BiometricPromptPurpose
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        active: Bool,
        modality: BiometricModality,
        anchor: NormalizedRect?,
        purpose: BiometricPromptPurpose = .authentication,
        metadata: ResponseMetadata
    ) {
        self.purpose = purpose
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.active = active
        self.modality = modality
        self.anchor = anchor
        self.metadata = metadata
    }
}

public struct BiometricEnrollmentResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let enrolled: Bool
    /// The device's sensor: `face` (Face ID), `fingerprint` (Touch ID), `none`;
    /// nil when unknown.
    public let sensor: BiometricModality?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        enrolled: Bool,
        sensor: BiometricModality? = nil,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.sensor = sensor
        self.enrolled = enrolled
        self.metadata = metadata
    }
}

public enum BiometricMatchOutcome: String, Codable, Hashable, Sendable {
    case match
    case nonMatch = "non-match"
}

public struct BiometricMatchResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let outcome: BiometricMatchOutcome
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        outcome: BiometricMatchOutcome,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.outcome = outcome
        self.metadata = metadata
    }
}
