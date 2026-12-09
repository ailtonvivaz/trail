/// Whether the host has the toolchain a platform adapter needs at all.
///
/// Neither iOS nor Android is mandatory. An absent toolchain is an informational setup fact —
/// never degradation. A toolchain that is present but fails stays a discovery/readiness failure.
/// Adapters decide from resolution evidence (paths, versions), never from a generic error code.
public enum HostPlatformConfiguration: Sendable, Hashable {
    case configured
    case notConfigured(HostPlatformSetup)
}

/// Stable reason codes for an absent toolchain.
public enum HostPlatformSetupReason: String, Codable, Sendable, Hashable, CaseIterable {
    /// No full Xcode selected (none installed, or only Command Line Tools).
    case xcodeNotInstalled = "xcode_not_installed"
    /// An Xcode older than the supported major is selected.
    case xcodeUnsupported = "xcode_unsupported"
    /// The host macOS is older than the iOS Simulator adapter requires.
    case macOSUnsupported = "macos_unsupported"
    /// No adb/emulator was found through ANDROID_HOME, ANDROID_SDK_ROOT or PATH.
    case androidSDKNotFound = "android_sdk_not_found"
}

public struct HostPlatformSetup: Codable, Sendable, Hashable {
    public let adapterID: String
    public let platform: DevicePlatform
    public let reason: HostPlatformSetupReason

    public init(adapterID: String, platform: DevicePlatform, reason: HostPlatformSetupReason) {
        self.adapterID = adapterID
        self.platform = platform
        self.reason = reason
    }

    public var diagnostic: SafeDiagnostic {
        SafeDiagnostic(
            code: "host_platform_not_configured",
            message: "This host platform's toolchain is not installed; the platform is optional.",
            fields: [
                .init(key: "adapterId", value: adapterID),
                .init(key: "platform", value: platform.rawValue),
                .init(key: "reason", value: reason.rawValue),
            ]
        )
    }
}
