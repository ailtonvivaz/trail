import Foundation
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

public protocol IOSSimulatorHostAccessibilitySettingsControlling: Sendable {
    func readHostSetting(
        _ key: AccessibilitySettingKey,
        deviceUDID: String
    ) async throws -> String

    func setHostSetting(
        _ key: AccessibilitySettingKey,
        value: String,
        deviceUDID: String
    ) async throws
}

public protocol IOSSimulatorGuestAccessibilitySettingsControlling: Sendable {
    func readGuestSettings(
        deviceUDID: String
    ) async throws -> [AccessibilitySettingKey: AccessibilitySettingState]

    func setGuestSetting(
        _ key: AccessibilitySettingKey,
        value: String,
        deviceUDID: String
    ) async throws
}

public actor IOSSimulatorGuestAccessibilitySettingsController:
    IOSSimulatorGuestAccessibilitySettingsControlling
{
    private let helper: IOSSimulatorGuestHelper
    private static let logger = TrailLogger(.ios, "accessibility.settings-helper")
    static let recipe = IOSSimulatorGuestHelperRecipe(
        name: "trail-sim-accessibility-settings",
        source: Bundle.module.url(forResource: "trail-sim-accessibility-settings", withExtension: "m"),
        version: "v3",
        frameworks: ["CoreFoundation"]
    )

    public init(
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting
    ) {
        helper = IOSSimulatorGuestHelper(
            recipe: Self.recipe,
            configuration: configuration,
            commandExecutor: commandExecutor
        )
    }

    public func readGuestSettings(
        deviceUDID: String
    ) async throws -> [AccessibilitySettingKey: AccessibilitySettingState] {
        let output = try await runHelper(deviceUDID: deviceUDID, arguments: ["status"])
        guard let data = output.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The iOS accessibility settings helper returned invalid JSON."
            )
        }
        var result: [AccessibilitySettingKey: AccessibilitySettingState] = [:]
        for key in AccessibilitySettingsCatalog.iOS.map(\.key) where !key.isFastHostSetting {
            guard let state = object[key.rawValue] as? [String: Any],
                  let supported = state["supported"] as? Bool
            else {
                result[key] = try AccessibilitySettingState(
                    key: key,
                    supported: false,
                    reason: "The helper omitted or malformed this setting."
                )
                continue
            }
            if supported, let value = state["value"] as? String {
                do {
                    try AccessibilitySettingsCatalog.validate(
                        key: key,
                        value: value,
                        in: AccessibilitySettingsCatalog.iOS
                    )
                    result[key] = try AccessibilitySettingState(
                        key: key,
                        value: value,
                        supported: true
                    )
                } catch {
                    Self.logger.debug(
                        "Accessibility helper value rejected setting=\(key, privacy: .public) value=\(value, privacy: .private) cause=\(error: error)"
                    )
                    result[key] = try AccessibilitySettingState(
                        key: key,
                        supported: false,
                        reason: "The helper returned an unsupported value: \(value)."
                    )
                }
            } else {
                result[key] = try AccessibilitySettingState(
                    key: key,
                    supported: false,
                    reason: state["reason"] as? String ?? "The private setting is unavailable."
                )
            }
        }
        return result
    }

    public func setGuestSetting(
        _ key: AccessibilitySettingKey,
        value: String,
        deviceUDID: String
    ) async throws {
        guard !key.isFastHostSetting else {
            throw TrailError(
                code: .invalidArgument,
                message: "The guest helper cannot mutate a host accessibility setting."
            )
        }
        try AccessibilitySettingsCatalog.validate(
            key: key,
            value: value,
            in: AccessibilitySettingsCatalog.iOS
        )
        _ = try await runHelper(
            deviceUDID: deviceUDID,
            arguments: ["set", key.rawValue, value]
        )
    }

    private func runHelper(deviceUDID: String, arguments: [String]) async throws -> String {
        let result = try await helper.run(deviceUDID: deviceUDID, arguments: arguments)
        guard result.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS accessibility settings helper failed.",
                retryable: true,
                details: [.init(key: "settingHelper", value: result.standardError)]
            )
        }
        return result.standardOutput
    }
}
