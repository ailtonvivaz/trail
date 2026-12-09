import Foundation

/// What a physical device the Mac cannot use yet asks of its user: trust the Mac, plug the cable,
/// unlock, a newer OS. The words are String Catalog keys the app that shows them carries
/// (`device.unavailable.<key>.title` / `.detail`); Trail Desktop and the mobile app read the same
/// daemon diagnostic the same way.
public struct PhysicalDeviceGuidance: Equatable, Sendable {
    /// A connected device whose diagnostic Trail cannot work around on the spot (a system older
    /// than Trail supports): it still reads "Needs Attention", in the Unavailable group, and the
    /// mobile app, which lists only devices that can be used, leaves it out.
    public static func keepsDeviceUnavailable(diagnosticCode: String?) -> Bool {
        diagnosticCode == "os_version_unsupported"
    }

    public let systemImage: String
    public let title: LocalizedStringResource
    public let detail: LocalizedStringResource

    /// What the device list knows of a physical device that is unavailable.
    public struct Device: Equatable, Sendable {
        public var diagnosticCode: String?
        public var isAndroid: Bool
        /// The daemon's own number for `os_version_unsupported`: the iOS major version or the
        /// Android SDK level.
        public var minimumVersion: Int?
        /// Trail was asked to use the device.
        public var usageRequested: Bool
        /// The daemon says the device is gone with no route that comes back by itself.
        public var isDisconnected: Bool
        /// The device was last reached over Wi-Fi.
        public var lastReachedOverNetwork: Bool

        public init(
            diagnosticCode: String?,
            isAndroid: Bool,
            minimumVersion: Int? = nil,
            usageRequested: Bool = false,
            isDisconnected: Bool = false,
            lastReachedOverNetwork: Bool = false
        ) {
            self.diagnosticCode = diagnosticCode
            self.isAndroid = isAndroid
            self.minimumVersion = minimumVersion
            self.usageRequested = usageRequested
            self.isDisconnected = isDisconnected
            self.lastReachedOverNetwork = lastReachedOverNetwork
        }
    }

    public init?(_ device: Device) {
        // In use and gone with no Wi-Fi route that comes back by itself: only the cable brings it back.
        if device.diagnosticCode == "device_disconnected", device.usageRequested, device.isDisconnected {
            self.init(key: "device_disconnected_cable_in_use", systemImage: "cable.connector.slash")
            return
        }
        // Not in use and last reached over the cable: point at the cable, not at Wi-Fi.
        if device.diagnosticCode == "device_disconnected", !device.usageRequested, !device.lastReachedOverNetwork {
            self.init(key: "device_disconnected_cable", systemImage: "cable.connector.slash")
            return
        }
        self.init(code: device.diagnosticCode, isAndroid: device.isAndroid, minimumVersion: device.minimumVersion)
    }

    private init(key: String, systemImage: String) {
        self.systemImage = systemImage
        title = LocalizedStringResource(String.LocalizationValue(stringLiteral: "device.unavailable.\(key).title"))
        detail = LocalizedStringResource(String.LocalizationValue(stringLiteral: "device.unavailable.\(key).detail"))
    }

    /// Without `minimumVersion` the title says a newer version is needed, with no number.
    public init?(code: String?, isAndroid: Bool, minimumVersion: Int? = nil) {
        let key: String
        var versionedTitle: LocalizedStringResource?
        switch (code, isAndroid) {
        case ("device_untrusted", true):
            key = "device_untrusted.android"
            systemImage = "lock.shield"
        case ("device_untrusted", false):
            key = "device_untrusted.ios"
            systemImage = "lock.shield"
        case ("device_disconnected", _):
            key = "device_disconnected"
            systemImage = "cable.connector.slash"
        // macOS blocks Trail's Local Network access: Wi-Fi cannot come back until the user allows it.
        case ("local_network_denied", _):
            key = "local_network_denied"
            systemImage = "wifi.exclamationmark"
        case ("os_version_unsupported", true):
            key = "os_version_unsupported.android"
            systemImage = "exclamationmark.triangle.fill"
            if let level = minimumVersion {
                versionedTitle = "device.unavailable.os_version_unsupported.android.title \(Self.androidVersionName(sdkLevel: level))"
            } else {
                versionedTitle = "device.unavailable.os_version_unsupported.android.title_unversioned"
            }
        case ("os_version_unsupported", false):
            key = "os_version_unsupported.ios"
            systemImage = "exclamationmark.triangle.fill"
            if let major = minimumVersion {
                versionedTitle = "device.unavailable.os_version_unsupported.ios.title \(major)"
            } else {
                versionedTitle = "device.unavailable.os_version_unsupported.ios.title_unversioned"
            }
        case ("blocked_by_oem", true):
            key = "blocked_by_oem"
            systemImage = "hand.raised.fill"
        case ("requires_unlock", _):
            key = "requires_unlock"
            systemImage = "lock.fill"
        case ("screen_off", _):
            key = "screen_off"
            systemImage = "moon.fill"
        case ("developer_mode_disabled", false):
            key = "developer_mode_disabled"
            systemImage = "hammer.fill"
        default:
            return nil
        }
        title = versionedTitle
            ?? LocalizedStringResource(String.LocalizationValue(stringLiteral: "device.unavailable.\(key).title"))
        detail = LocalizedStringResource(String.LocalizationValue(stringLiteral: "device.unavailable.\(key).detail"))
    }

    /// The Android release name of an SDK level, as the person knows it ("8.0" for 26).
    public static func androidVersionName(sdkLevel: Int) -> String {
        switch sdkLevel {
        case 26: "8.0"
        case 27: "8.1"
        case 28: "9"
        case 29: "10"
        case 30: "11"
        case 31: "12"
        case 32: "12L"
        case 33: "13"
        case 34: "14"
        case 35: "15"
        case 36: "16"
        default: "API \(sdkLevel)"
        }
    }

    /// The guidance as the surface ladder carries it; the words stay with the caller.
    public var surfaceGuidance: DeviceSurfaceGuidance {
        DeviceSurfaceGuidance(token: title.key, systemImage: systemImage)
    }
}
