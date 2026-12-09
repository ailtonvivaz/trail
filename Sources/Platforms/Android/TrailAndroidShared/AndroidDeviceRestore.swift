import Foundation
import TrailRuntime

/// One native change that puts an Android setting back. `Codable`: the restore ledger stores
/// it on disk BEFORE the first change, so a daemon that dies mid-Session still undoes it later.
package enum AndroidSettingRestoreOperation: Codable, Sendable, Hashable {
    case uiModeNight(String)
    /// `value == nil` means the setting was absent: restoring deletes it.
    case setting(namespace: String, name: String, value: String?)
    /// `nil`: no override, `wm density reset`.
    case wmDensity(Int?)

    /// One shell command (`cmd`, `settings` or `wm`) of the device.
    package var command: String {
        switch self {
        case let .uiModeNight(mode):
            "cmd uimode night \(mode)"
        case let .wmDensity(density):
            density.map { "wm density \($0)" } ?? "wm density reset"
        case let .setting(namespace, name, value):
            if let value {
                "settings put \(namespace) \(name) \(AndroidShell.quote(value))"
            } else {
                "settings delete \(namespace) \(name)"
            }
        }
    }
}

/// What a physical Android device had for one accessibility setting before Trail changed it: the
/// value of the restore ledger entry `DeviceRestoreKey.androidAccessibility(_:)`.
package struct AndroidAccessibilityRestore: Codable, Sendable, Hashable {
    /// `AccessibilitySettingKey.rawValue`.
    package let setting: String
    package let operations: [AndroidSettingRestoreOperation]

    package init(setting: String, operations: [AndroidSettingRestoreOperation]) {
        self.setting = setting
        self.operations = operations
    }

    /// The operations as one shell line; each one must succeed for the next to run.
    package var command: String {
        operations.map(\.command).joined(separator: " && ")
    }
}

/// The clipboard text a physical Android device had before Trail wrote to it: the value of the
/// ledger entry `DeviceRestoreKey.clipboardText`. The Runner reads the primary clip as text, so a
/// clip that is not text (an image, a URI) reads as its text form or as empty and cannot come back
/// as it was; the write confirmation says so.
package struct AndroidClipboardRestore: Codable, Sendable, Hashable {
    package let text: String

    package init(text: String) {
        self.text = text
    }
}

package extension DeviceRestoreKey {
    private static let androidAccessibilityPrefix = "android.accessibility."

    /// The ledger key of one Android accessibility setting (`AccessibilitySettingKey.rawValue`).
    static func androidAccessibility(_ setting: String) -> DeviceRestoreKey {
        DeviceRestoreKey(rawValue: androidAccessibilityPrefix + setting)
    }

    /// The setting this key undoes, `nil` for any other key.
    var androidAccessibilitySetting: String? {
        guard rawValue.hasPrefix(Self.androidAccessibilityPrefix) else { return nil }
        let setting = String(rawValue.dropFirst(Self.androidAccessibilityPrefix.count))
        return setting.isEmpty ? nil : setting
    }
}
