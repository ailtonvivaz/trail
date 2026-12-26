import Foundation

struct DesktopBiometricsTarget: Hashable, Sendable {
    let deviceID: String
}

struct DesktopBiometricsEpoch: Hashable, Sendable {
    let target: DesktopBiometricsTarget
    let revision: UInt64
}

enum DesktopBiometricModality: String, Hashable, Sendable, CaseIterable {
    case face
    case fingerprint
    case iris
    case unknown
    case none
}

extension DesktopBiometricModality {
    /// The platform's name for it: an iPhone's fingerprint sensor is Touch ID.
    func title(on platform: DesktopDevicePlatform) -> LocalizedStringResource {
        switch self {
        case .face: "surface.biometric.face"
        case .fingerprint: platform == .iOS ? "surface.biometric.touch_id" : "surface.biometric.fingerprint"
        case .iris: "surface.biometric.iris"
        case .unknown, .none: "surface.biometric.generic"
        }
    }

    /// "Face ID Enrolled", "Touch ID Enrolled", or the generic "Biometrics Enrolled".
    func enrolledTitle(on platform: DesktopDevicePlatform) -> LocalizedStringResource {
        switch self {
        case .face: "biometrics.enrolled_toggle.face"
        case .fingerprint: platform == .iOS ? "biometrics.enrolled_toggle.touch_id" : "biometrics.enrolled_toggle.fingerprint"
        case .iris, .unknown, .none: "biometrics.enrolled_toggle"
        }
    }

    var systemImage: String {
        switch self {
        case .face: "trail.face"
        case .fingerprint: "trail.fingerprint"
        case .iris: "eye"
        case .unknown, .none: "person.badge.key"
        }
    }
}

struct DesktopBiometricAnchor: Hashable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct DesktopBiometricPromptSnapshot: Hashable, Sendable {
    let target: DesktopBiometricsTarget
    let sessionID: String
    let generation: UInt64
    let active: Bool
    let modality: DesktopBiometricModality
    let anchor: DesktopBiometricAnchor?
    let correlationID: String
    /// Settings enrolling (Android, the user by hand) rather than an app asking: the answer is a
    /// touch of the sensor, from the pill, not the glass card.
    var purpose: DesktopBiometricPromptPurpose = .authentication

    /// An app (or the system) asks the user to authenticate: the glass card answers it.
    var asksToAuthenticate: Bool { active && purpose == .authentication }
    /// Settings waits for the sensor while enrolling.
    var waitsForEnrollmentTouch: Bool { active && purpose == .enrollment }

    /// The same prompt state as `other`, apart from the read that saw it (every read carries its
    /// own correlation ID).
    func observesSame(as other: DesktopBiometricPromptSnapshot) -> Bool {
        target == other.target && sessionID == other.sessionID && generation == other.generation
            && active == other.active && modality == other.modality && anchor == other.anchor
            && purpose == other.purpose
    }
}

enum DesktopBiometricPromptPurpose: Hashable, Sendable {
    case authentication
    case enrollment
}

struct DesktopBiometricEnrollmentSnapshot: Hashable, Sendable {
    let target: DesktopBiometricsTarget
    let sessionID: String
    let generation: UInt64
    let enrolled: Bool
    /// The device's sensor; nil when the daemon cannot tell.
    let sensor: DesktopBiometricModality?
    let correlationID: String
}

enum DesktopBiometricMatchOutcome: Hashable, Sendable {
    case match
    case nonMatch
}

struct DesktopBiometricMatchReceipt: Hashable, Sendable {
    let target: DesktopBiometricsTarget
    let sessionID: String
    let generation: UInt64
    let outcome: DesktopBiometricMatchOutcome
    let correlationID: String
}

enum DesktopBiometricsOperationStatus: Hashable, Sendable {
    case ready
    case degraded
    case unavailable
}

struct DesktopBiometricsDiagnostic: Hashable, Sendable {
    let code: String
}

struct DesktopBiometricsOperationAvailability: Hashable, Sendable {
    let status: DesktopBiometricsOperationStatus
    let diagnostic: DesktopBiometricsDiagnostic?

    var isUsable: Bool { status != .unavailable }
}

struct DesktopBiometricsCapability: Hashable, Sendable {
    let detectPrompt: DesktopBiometricsOperationAvailability
    let getEnrollment: DesktopBiometricsOperationAvailability
    let setEnrollment: DesktopBiometricsOperationAvailability
    let match: DesktopBiometricsOperationAvailability
    let nonMatch: DesktopBiometricsOperationAvailability

    var hasUsableOperation: Bool {
        detectPrompt.isUsable
            || getEnrollment.isUsable
            || setEnrollment.isUsable
            || match.isUsable
            || nonMatch.isUsable
    }

    func responseAvailability(
        for outcome: DesktopBiometricMatchOutcome
    ) -> DesktopBiometricsOperationAvailability {
        switch outcome {
        case .match: match
        case .nonMatch: nonMatch
        }
    }
}

enum BiometricsPresentationState: Hashable, Sendable {
    case inactive
    case loading
    case ready
    case unavailable(PresentationError)
    case failed(PresentationError)
}

enum DesktopBiometricsMutation: Hashable, Sendable {
    case enrollment(Bool)
    case response(DesktopBiometricMatchOutcome)
}

enum DesktopBiometricsServiceError: Error, Hashable, Sendable {
    case invalidResponse(String)

    var technicalCode: String {
        switch self {
        case let .invalidResponse(code): code
        }
    }
}
