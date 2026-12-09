import Foundation

/// Something Trail does to a device that may need a guest feature to be running.
///
/// The identifier is what a person sees in the explanation and in the remediation, so it reads
/// like the thing they asked for rather than like a function name.
public struct SimulatorAction: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    /// Opening a universal link: an `https` URL that an app may claim.
    public static let openUniversalLink = SimulatorAction("open-url-https")
    /// Putting a photo or a video into the guest's library.
    public static let addMedia = SimulatorAction("add-media")

    /// Granting or revoking one privacy permission. The service is the vocabulary the
    /// Permissions inspector already uses (`photos`, `contacts`, `tracking`…).
    public static func permission(_ service: String) -> SimulatorAction {
        SimulatorAction("permission:\(service)")
    }
}

/// Which guest features an action needs to mean anything.
///
/// This is the product's own knowledge, in one place, so the CLI, the MCP and the Desktop refuse
/// and explain identically. It only ever leads to a question: Trail detects, explains
/// and offers, and never turns a service back on by itself.
public struct SimulatorFeatureRequirementMap: Sendable {
    private let requirements: [SimulatorAction: [SimulatorFeatureID]]

    public init(_ requirements: [SimulatorAction: [SimulatorFeatureID]]) {
        self.requirements = requirements
    }

    public func features(for action: SimulatorAction) -> [SimulatorFeatureID] {
        requirements[action] ?? []
    }

    public var actions: Set<SimulatorAction> { Set(requirements.keys) }

    /// What Trail knows today.
    ///
    /// A permission is here because granting it still writes to TCC and still reports success
    /// while the service behind it is gone — the app under test then fails as if it had a bug,
    /// which is the exact failure this feature exists to prevent.
    public static let standard = SimulatorFeatureRequirementMap([
        .openUniversalLink: [SimulatorFeatureID("universal-links")],
        .addMedia: [SimulatorFeatureID("photos-library")],
        .permission("photos"): [SimulatorFeatureID("photos-library")],
        .permission("media-library"): [SimulatorFeatureID("photos-library")],
        .permission("contacts"): [SimulatorFeatureID("contacts")],
        .permission("calendar"): [SimulatorFeatureID("calendar-reminders")],
        .permission("reminders"): [SimulatorFeatureID("calendar-reminders")],
        .permission("health"): [SimulatorFeatureID("health-home-fitness")],
        .permission("tracking"): [SimulatorFeatureID("tracking-transparency")],
        .permission("siri"): [SimulatorFeatureID("siri-intelligence")],
        .permission("speech-recognition"): [SimulatorFeatureID("siri-intelligence")],
    ])
}
