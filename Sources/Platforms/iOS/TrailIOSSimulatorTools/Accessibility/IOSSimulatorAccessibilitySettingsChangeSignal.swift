import Foundation
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: AccessibilitySettingsChangeObserving {
    /// The preference files the accessibility settings persist to inside the device's data
    /// directory: the `AXS` toggles and contrast (`com.apple.Accessibility`), the content size
    /// (`com.apple.UIKit`), the appearance, the global domain the display settings fall back
    /// to, and VoiceOver's speaking rate (`com.apple.SpeakSelection`, written by `AXSettings`; the
    /// screen reader topic re-reads on it, R5). cfprefsd replaces them atomically, which the
    /// watcher's folder source sees.
    static let accessibilitySettingsPreferenceFiles = [
        "com.apple.Accessibility.plist",
        "com.apple.SpeakSelection.plist",
        "com.apple.UIKit.plist",
        "com.apple.uikitservices.userInterfaceStyleMode.plist",
        ".GlobalPreferences.plist",
    ]

    /// Signals on writes to those files (file-system events, no process spawned). A signal is any
    /// change to them, not only a setting the catalog lists: the reader drops an unchanged reading.
    public func accessibilitySettingsChanges(deviceID: DeviceID) async throws -> AsyncStream<Void> {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Tools provider cannot serve this device namespace."
            )
        }
        let data = IOSSimulatorNotificationSettingsController.simulatorDataDirectory(
            udid: deviceID.nativeIdentifier
        )
        return IOSSimulatorPermissionsChangeWatcher.open(
            targets: Self.accessibilitySettingsTargets(simulatorDataDirectory: data),
            boundary: data,
            label: "ax-\(deviceID.nativeIdentifier)"
        )
    }

    static func accessibilitySettingsTargets(
        simulatorDataDirectory data: URL
    ) -> [IOSSimulatorPermissionsChangeWatcher.Target] {
        [
            IOSSimulatorPermissionsChangeWatcher.Target(
                directory: data.appendingPathComponent("Library/Preferences", isDirectory: true),
                files: accessibilitySettingsPreferenceFiles
            ),
        ]
    }
}
