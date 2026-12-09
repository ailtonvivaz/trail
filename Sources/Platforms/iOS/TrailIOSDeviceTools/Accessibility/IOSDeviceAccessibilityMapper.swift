import Foundation
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// Maps between Trail's accessibility vocabulary (`AccessibilitySettingKey` and the iOS steps of
/// `AccessibilitySettingsCatalog.iOS`) and the wire values of the device's configuration service. Pure.
///
/// What the service has: appearance, text size, Reduce Motion, Reduce Transparency, Increase Contrast (read by the
/// `getdeviceincreasecontrast` action, see `IOSDeviceConfigurationActions`), Show Borders (which IS the iOS 27 Button
/// Shapes) and the color filter. What it does not have (bold text, invert colors, display size) is absent from
/// the catalog.
///
/// The size names of the wire are camelCase (proven on a device); the color-filter names are the service's own.
/// A name the tables do not know reads as an unsupported state with a reason (never a wrong value), and a restore
/// always writes back the raw wire value the device had, so an unknown name is still put back exactly.
enum IOSDeviceAccessibilityMapper {
    /// The settings a physical iPhone offers, in the canonical catalog order.
    static let catalog: [AccessibilitySettingDescriptor] = {
        let physical: Set<AccessibilitySettingKey> = [
            .appearance, .textSize, .increaseContrast, .reduceMotion, .reduceTransparency, .buttonShapes, .colorFilter,
        ]
        return AccessibilitySettingsCatalog.iOS.filter { physical.contains($0.key) }
    }()

    static var catalogKeys: [AccessibilitySettingKey] { catalog.map(\.key) }

    /// The service setting behind a catalog key.
    static func setting(for key: AccessibilitySettingKey) -> IOSDeviceConfigurationSetting? {
        switch key {
        case .appearance: .appearance
        case .textSize: .textSize
        case .reduceMotion: .reduceMotion
        case .reduceTransparency: .reduceTransparency
        case .increaseContrast: .increaseContrast
        case .buttonShapes: .showBorders
        case .colorFilter: .colorFilter
        case .displaySize, .boldText, .invertColors: nil
        }
    }

    // MARK: Snapshot

    /// The typed read plus Increase Contrast, which the typed read does not carry: it comes from its own action. A
    /// connection that cannot invoke it (or a device that refuses) lists it as unreadable, never as a wrong value.
    static func readSnapshot(_ connection: any IOSDeviceStateToolsConnection) async throws -> IOSDeviceConfigurationSnapshot {
        let base = try await connection.configurationServices().readSettings()
        var values = base.values
        var unreadable = base.unreadable
        guard values[.increaseContrast] == nil else { return base }
        do {
            let enabled = try await IOSDeviceConfigurationActions.increaseContrast(connection.deviceServices())
            values[.increaseContrast] = enabled ? "true" : "false"
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            IOSDeviceToolsLog.state.debug(
                "increase contrast could not be read",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            unreadable[.increaseContrast] = "the increase contrast getter failed"
        }
        return IOSDeviceConfigurationSnapshot(values: values, unreadable: unreadable)
    }

    // MARK: Names

    /// `UIContentSizeCategory` step -> the service's size name (camelCase).
    static let textSizeWireNames: [String: String] = [
        "XS": "extraSmall",
        "S": "small",
        "M": "medium",
        "L": "large",
        "XL": "extraLarge",
        "XXL": "extraExtraLarge",
        "XXXL": "extraExtraExtraLarge",
        "AX1": "accessibilityMedium",
        "AX2": "accessibilityLarge",
        "AX3": "accessibilityExtraLarge",
        "AX4": "accessibilityExtraExtraLarge",
        "AX5": "accessibilityExtraExtraExtraLarge",
    ]

    /// Catalog color filter -> the service's preset name.
    static let colorFilterWireNames: [String: String] = [
        "grayscale": "Grayscale",
        "protanopia": "Protanopia",
        "deuteranopia": "Deuteranopia",
        "tritanopia": "Tritanopia",
    ]

    // MARK: Reading

    /// The state of `key` in a read. A setting the device refused, or whose value the tables do not know, is
    /// unsupported with a reason.
    static func state(
        for key: AccessibilitySettingKey,
        in snapshot: IOSDeviceConfigurationSnapshot
    ) throws -> AccessibilitySettingState {
        guard let setting = setting(for: key) else {
            return try AccessibilitySettingState(key: key, supported: false, reason: "ios_device_setting_not_offered")
        }
        if let reason = snapshot.unreadable[setting] {
            IOSDeviceToolsLog.state.debug(
                "an accessibility setting could not be read",
                ["setting": .private(key.rawValue), "reason": .private(reason)]
            )
            return try AccessibilitySettingState(key: key, supported: false, reason: "ios_device_setting_unreadable")
        }
        guard let json = snapshot.values[setting] else {
            return try AccessibilitySettingState(key: key, supported: false, reason: "ios_device_setting_missing")
        }
        guard let value = catalogValue(for: key, wireJSON: json) else {
            IOSDeviceToolsLog.state.debug(
                "an accessibility setting has a value the tables do not know",
                ["setting": .private(key.rawValue), "raw": .private(json)]
            )
            return try AccessibilitySettingState(key: key, supported: false, reason: "ios_device_value_unrecognized")
        }
        return try AccessibilitySettingState(key: key, value: value, supported: true)
    }

    /// The catalog value of a wire value, `nil` when unknown.
    static func catalogValue(for key: AccessibilitySettingKey, wireJSON: String) -> String? {
        guard let object = jsonObject(wireJSON) else { return nil }
        switch key {
        case .appearance:
            guard let name = object as? String, ["light", "dark"].contains(name) else { return nil }
            return name
        case .textSize:
            guard let name = object as? String else { return nil }
            return textSizeWireNames.first { $0.value == name }?.key
        case .reduceMotion, .reduceTransparency, .increaseContrast, .buttonShapes:
            guard let flag = object as? Bool else { return nil }
            return flag ? "on" : "off"
        case .colorFilter:
            guard let filter = object as? [String: Any], let enabled = filter["enabled"] as? Bool else { return nil }
            guard enabled else { return "none" }
            guard let name = filter["filterType"] as? String else { return nil }
            return colorFilterWireNames.first { $0.value.caseInsensitiveCompare(name) == .orderedSame }?.key
        case .displaySize, .boldText, .invertColors:
            return nil
        }
    }

    // MARK: Writing

    /// The wire value (JSON text) of a catalog value, `nil` when the pair is not one the service takes.
    static func wireJSON(for key: AccessibilitySettingKey, value: String) -> String? {
        switch key {
        case .appearance:
            return ["light", "dark"].contains(value) ? jsonText(value) : nil
        case .textSize:
            return textSizeWireNames[value].flatMap(jsonText)
        case .reduceMotion, .reduceTransparency, .increaseContrast, .buttonShapes:
            switch value {
            case "on": return "true"
            case "off": return "false"
            default: return nil
            }
        case .colorFilter:
            if value == "none" { return #"{"enabled":false}"# }
            guard let name = colorFilterWireNames[value] else { return nil }
            return #"{"enabled":true,"filterType":"# + (jsonText(name) ?? "null") + "}"
        case .displaySize, .boldText, .invertColors:
            return nil
        }
    }

    // MARK: JSON text

    private static func jsonObject(_ text: String) -> Any? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private static func jsonText(_ string: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
