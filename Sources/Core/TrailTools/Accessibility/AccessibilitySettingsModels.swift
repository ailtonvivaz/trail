import TrailRuntime

public enum AccessibilitySettingsReadMode: String, Codable, Hashable, Sendable, CaseIterable {
    case fast
    case full
}

/// Every accessibility setting Trail knows on any platform.
///
/// A device's catalog lists only the settings its platform has, in this canonical order; a
/// setting the platform lacks (button shapes on Android, display size on iOS) is absent from
/// that catalog rather than reported as unsupported.
public enum AccessibilitySettingKey: String, Codable, Hashable, Sendable, CaseIterable {
    case appearance
    case textSize = "text-size"
    case displaySize = "display-size"
    case boldText = "bold-text"
    case increaseContrast = "increase-contrast"
    case reduceMotion = "reduce-motion"
    case reduceTransparency = "reduce-transparency"
    case buttonShapes = "button-shapes"
    case invertColors = "invert-colors"
    case colorFilter = "color-filter"

    public static let catalogOrder: [Self] = [
        .appearance, .textSize, .displaySize, .boldText, .increaseContrast, .reduceMotion,
        .reduceTransparency, .buttonShapes, .invertColors, .colorFilter,
    ]

    public var isFastHostSetting: Bool {
        self == .appearance || self == .textSize || self == .increaseContrast
    }
}

public enum AccessibilitySettingKind: String, Codable, Hashable, Sendable {
    case toggle
    case choice
}

/// One setting the platform has. `acceptedValues` are the platform's own steps, recorded as the
/// platform names them (`L`, `AX1` on iOS; `1.15x`, a density in dpi on Android) — data, never
/// translated. A choice may be empty when the device could not report its steps; its state is
/// then unsupported with a reason.
public struct AccessibilitySettingDescriptor: Codable, Hashable, Sendable {
    public let key: AccessibilitySettingKey
    public let kind: AccessibilitySettingKind
    public let acceptedValues: [String]
    public let note: String?

    public init(
        key: AccessibilitySettingKey,
        kind: AccessibilitySettingKind,
        acceptedValues: [String],
        note: String? = nil
    ) {
        self.key = key
        self.kind = kind
        self.acceptedValues = acceptedValues
        self.note = note
    }
}

public enum AccessibilitySettingsCatalog {
    /// `UIContentSizeCategory` in order, named as iOS abbreviates them.
    public static let iOSContentSizes = [
        "XS", "S", "M", "L", "XL", "XXL", "XXXL", "AX1", "AX2", "AX3", "AX4", "AX5",
    ]

    public static let iOS: [AccessibilitySettingDescriptor] = [
        .init(key: .appearance, kind: .choice, acceptedValues: ["light", "dark"]),
        .init(key: .textSize, kind: .choice, acceptedValues: iOSContentSizes),
        .init(
            key: .boldText,
            kind: .toggle,
            acceptedValues: ["on", "off"],
            note: "Open applications may require relaunch."
        ),
        .init(key: .increaseContrast, kind: .toggle, acceptedValues: ["on", "off"]),
        .init(key: .reduceMotion, kind: .toggle, acceptedValues: ["on", "off"]),
        .init(key: .reduceTransparency, kind: .toggle, acceptedValues: ["on", "off"]),
        .init(key: .buttonShapes, kind: .toggle, acceptedValues: ["on", "off"]),
        .init(
            key: .invertColors,
            kind: .toggle,
            acceptedValues: ["on", "off"],
            note: "Invert colors uses iOS Smart Invert."
        ),
        .init(
            key: .colorFilter,
            kind: .choice,
            acceptedValues: ["none", "grayscale", "protanopia", "deuteranopia", "tritanopia"]
        ),
    ]

    /// Rejects a key the platform's catalog lacks (`capabilityUnavailable`) and a value outside
    /// the setting's steps (`invalidArgument`).
    public static func validate(
        key: AccessibilitySettingKey,
        value: String,
        in catalog: [AccessibilitySettingDescriptor]
    ) throws {
        guard let descriptor = catalog.first(where: { $0.key == key }) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The platform has no such accessibility setting.",
                details: [.init(key: "setting", value: key.rawValue)]
            )
        }
        guard descriptor.acceptedValues.contains(value) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The accessibility setting value is not one of the platform's steps.",
                details: [
                    .init(key: "setting", value: key.rawValue),
                    .init(key: "value", value: value),
                    .init(key: "acceptedValues", value: descriptor.acceptedValues.joined(separator: ",")),
                ]
            )
        }
    }

    /// Whether `keys` is a duplicate-free subsequence of the canonical order.
    public static func isCanonical(_ keys: [AccessibilitySettingKey]) -> Bool {
        var cursor = AccessibilitySettingKey.catalogOrder.startIndex
        for key in keys {
            guard let index = AccessibilitySettingKey.catalogOrder[cursor...].firstIndex(of: key)
            else { return false }
            cursor = index + 1
        }
        return true
    }

    /// The keys a read of `mode` reports for a platform catalog.
    public static func expectedKeys(
        mode: AccessibilitySettingsReadMode,
        catalog: [AccessibilitySettingDescriptor]
    ) -> [AccessibilitySettingKey] {
        let keys = catalog.map(\.key)
        return mode == .fast ? keys.filter(\.isFastHostSetting) : keys
    }

    /// A restore snapshot must name exactly the platform catalog's keys in canonical order.
    public static func validateRestoreSnapshot(
        _ settings: [AccessibilitySettingState],
        catalogKeys: [AccessibilitySettingKey]? = nil
    ) throws {
        let keys = settings.map(\.key)
        guard !keys.isEmpty, isCanonical(keys), catalogKeys.map({ $0 == keys }) ?? true else {
            throw TrailError(
                code: .invalidArgument,
                message: "Accessibility restore requires one full settings snapshot of this platform.",
                details: [.init(key: "settings", value: keys.map(\.rawValue).joined(separator: ","))]
            )
        }
    }
}

public struct AccessibilitySettingState: Codable, Hashable, Sendable {
    public let key: AccessibilitySettingKey
    public let value: String?
    public let supported: Bool
    public let reason: String?

    public init(
        key: AccessibilitySettingKey,
        value: String? = nil,
        supported: Bool,
        reason: String? = nil
    ) throws {
        guard supported == (value != nil),
              supported || reason != nil,
              value.map({ !$0.isEmpty && $0.utf8.count <= 64 }) ?? true
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Accessibility setting availability is inconsistent."
            )
        }
        self.key = key
        self.value = value
        self.supported = supported
        self.reason = reason
    }
}

public struct AccessibilitySettingsPayload: Hashable, Sendable {
    public let mode: AccessibilitySettingsReadMode
    public let catalog: [AccessibilitySettingDescriptor]
    public let settings: [AccessibilitySettingState]

    /// `catalog` is the platform's: only its settings, in canonical order. Every supported value
    /// must be one of its descriptor's steps.
    public init(
        mode: AccessibilitySettingsReadMode,
        catalog: [AccessibilitySettingDescriptor],
        settings: [AccessibilitySettingState]
    ) throws {
        guard !catalog.isEmpty,
              AccessibilitySettingsCatalog.isCanonical(catalog.map(\.key)),
              settings.map(\.key) == AccessibilitySettingsCatalog.expectedKeys(
                  mode: mode,
                  catalog: catalog
              )
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Accessibility settings must follow the platform catalog in canonical order."
            )
        }
        for state in settings {
            guard let value = state.value else { continue }
            try AccessibilitySettingsCatalog.validate(key: state.key, value: value, in: catalog)
        }
        self.mode = mode
        self.catalog = catalog
        self.settings = settings
    }
}

public struct AccessibilitySettingsResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let mode: AccessibilitySettingsReadMode
    public let catalog: [AccessibilitySettingDescriptor]
    public let settings: [AccessibilitySettingState]
}

public struct AccessibilitySettingMutationPayload: Hashable, Sendable {
    public let previous: AccessibilitySettingState
    public let current: AccessibilitySettingState

    public init(previous: AccessibilitySettingState, current: AccessibilitySettingState) {
        self.previous = previous
        self.current = current
    }
}

public struct AccessibilitySettingMutationResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let previous: AccessibilitySettingState
    public let current: AccessibilitySettingState
}
