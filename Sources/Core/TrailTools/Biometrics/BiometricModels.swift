import TrailRuntime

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

    public init(x: Double, y: Double, width: Double, height: Double) throws {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              x >= 0, y >= 0, width >= 0, height >= 0,
              x <= 1, y <= 1, width <= 1, height <= 1,
              x + width <= 1.000_001, y + height <= 1.000_001
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Normalized rectangles must remain inside the unit screen."
            )
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct BiometricPromptProviderPayload: Sendable {
    public let active: Bool
    public let modality: BiometricModality
    public let anchor: NormalizedRect?
    public let purpose: BiometricPromptPurpose

    public init(
        active: Bool,
        modality: BiometricModality,
        anchor: NormalizedRect? = nil,
        purpose: BiometricPromptPurpose = .authentication
    ) {
        self.active = active
        self.modality = modality
        self.anchor = anchor
        self.purpose = purpose
    }
}

public struct BiometricPromptResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let active: Bool
    public let modality: BiometricModality
    public let anchor: NormalizedRect?
    public let purpose: BiometricPromptPurpose

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        active: Bool,
        modality: BiometricModality,
        anchor: NormalizedRect?,
        purpose: BiometricPromptPurpose = .authentication
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.active = active
        self.modality = modality
        self.anchor = anchor
        self.purpose = purpose
    }
}

public struct BiometricEnrollmentResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let enrolled: Bool
    /// The device's sensor: `face` (Face ID), `fingerprint` (Touch ID), `none`; nil when unknown.
    public let sensor: BiometricModality?

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        enrolled: Bool,
        sensor: BiometricModality? = nil
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.enrolled = enrolled
        self.sensor = sensor
    }
}

public enum BiometricMatchOutcome: String, Codable, Hashable, Sendable {
    case match
    case nonMatch = "non-match"
}

public struct BiometricMatchResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let outcome: BiometricMatchOutcome

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        outcome: BiometricMatchOutcome
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.outcome = outcome
    }
}
