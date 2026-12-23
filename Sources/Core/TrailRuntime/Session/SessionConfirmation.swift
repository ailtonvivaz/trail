import Foundation

/// An effect a Session runs only once the person confirmed it. The raw value is stable wire:
/// CLI, MCP and Desktop show it, and the Desktop maps it to its own localized text.
public struct ConfirmableEffect: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let deviceRestart = ConfirmableEffect(rawValue: "device.restart")
    public static let applicationUninstall = ConfirmableEffect(rawValue: "application.uninstall")
    public static let applicationReset = ConfirmableEffect(rawValue: "application.reset")
    public static let locationSimulate = ConfirmableEffect(rawValue: "location.simulate")
    public static let clipboardWrite = ConfirmableEffect(rawValue: "clipboard.write")
    public static let accessibilitySettingsChange = ConfirmableEffect(rawValue: "accessibility.settings.change")
    public static let screenReaderToggle = ConfirmableEffect(rawValue: "screenReader.toggle")
    public static let accessibilityServiceRestart = ConfirmableEffect(rawValue: "accessibility.service.restart")
    public static let networkProxyRoute = ConfirmableEffect(rawValue: "network.proxy.route")
    /// Android uses it.
    public static let deviceStayAwake = ConfirmableEffect(rawValue: "device.stayAwake")
    /// Restarts the adb server every program on this Mac shares (host-level, no Session). Asked on
    /// every call.
    public static let adbServerRestart = ConfirmableEffect(rawValue: "adb.server.restart")
    /// Android uses it.
    public static let runnerInstall = ConfirmableEffect(rawValue: "runner.install")
}

public enum ConfirmationScope: String, Codable, Sendable {
    /// Confirmed once, it holds for that effect and subject until the Session ends. A new Session asks again.
    case session
    /// Asked on every call (restart).
    case everyCall
}

public struct ConfirmationRequest: Sendable, Hashable {
    public let effect: ConfirmableEffect
    public let scope: ConfirmationScope
    /// What a yes covers when the effect alone does not say it: the application whose data goes. A yes
    /// about one is not a yes about another. Nil when the effect is on the device itself.
    public let subject: String?
    /// English, for the agent and the CLI: what happens, in full ("Uninstalls com.x from this iPhone…").
    public let summary: String

    public init(
        effect: ConfirmableEffect,
        scope: ConfirmationScope = .session,
        subject: String? = nil,
        summary: String
    ) {
        self.effect = effect
        self.scope = scope
        self.subject = subject
        self.summary = summary
    }
}

/// What a Session remembers of a yes.
struct ConfirmedEffect: Hashable, Sendable {
    let effect: ConfirmableEffect
    let subject: String?

    init(_ request: ConfirmationRequest) {
        effect = request.effect
        subject = request.subject
    }
}

public extension TrailError {
    /// `confirmation_required` with details `effect`, `scope`, `summary`. Nothing ran.
    static func confirmationRequired(_ request: ConfirmationRequest) -> TrailError {
        TrailError(
            code: .confirmationRequired,
            message: "Confirmation is required: \(request.summary)",
            retryable: false,
            details: [
                .init(key: "effect", value: request.effect.rawValue),
                .init(key: "scope", value: request.scope.rawValue),
                .init(key: "summary", value: request.summary),
            ]
        )
    }
}

// `DeviceSessionAccess.requireConfirmation(_:confirmed:)` and `confirmedEffects()` live in
// `SessionHandle.swift`, next to the lease they act through.
