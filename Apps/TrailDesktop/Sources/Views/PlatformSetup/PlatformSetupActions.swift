import AppKit
import TrailClient

/// What a setup button does, shared by the Settings row and the sidebar footer so both behave the
/// same. Buttons only ask the controller (or open something outside Trail); the new state comes
/// back on the `platformSetup` topic.
@MainActor
struct PlatformSetupActions {
    let controller: PlatformSetupController
    let platform: DevicePlatform

    /// Whether a click on the primary button asks for the license first: the plan downloads
    /// packages and some of their licenses are not accepted yet. The caller presents
    /// `PlatformLicenseSheet(onAccept:)`; Accept runs `perform(.start, …)`.
    func requestsLicense(_ content: PlatformSetupRowContent) -> Bool {
        guard let primary = content.primary else { return false }
        return primary.action == .start && primary.downloads && !primary.disabled && !content.licenseIDs.isEmpty
    }

    func perform(_ action: PlatformSetupRowContent.Action, content: PlatformSetupRowContent) {
        switch action {
        case .start:
            controller.start(platform, acceptedLicenses: content.licenseIDs)
        case .getXcode, .updateXcode:
            NSWorkspace.shared.open(Self.xcodeAppStoreURL)
        case .openXcode:
            openXcode()
        case .otherXcodeVersions:
            NSWorkspace.shared.open(Self.xcodeDownloadsURL)
        case .storage:
            NSWorkspace.shared.open(Self.storageSettingsURL)
        case .custom:
            break  // the row's `customAction` handles it
        }
    }

    /// The Xcode the entry names (its developer directory sits inside `Xcode.app`), else the one
    /// Launch Services knows by bundle identifier.
    private func openXcode() {
        if let path = controller.entry(for: platform)?.toolchain?.path,
           let range = path.range(of: ".app") {
            NSWorkspace.shared.open(URL(fileURLWithPath: String(path[..<range.upperBound])))
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(Self.xcodeAppStoreURL)
        }
    }

    private static let xcodeAppStoreURL = URL(string: "macappstore://apps.apple.com/app/xcode/id497799835")!
    private static let xcodeDownloadsURL = URL(string: "https://developer.apple.com/download/")!
    private static let storageSettingsURL = URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!
}

extension PlatformSetupRowContent.Action {
    /// The title of a secondary offer built from an action (the detail link, the hint button).
    var offerTitle: LocalizedStringResource? {
        switch self {
        case .openXcode: "platform_setup.action.open_xcode"
        case .otherXcodeVersions: "platform_setup.action.other_xcode_versions"
        case .getXcode: "platform_setup.action.get_xcode"
        case .updateXcode: "platform_setup.action.update_xcode"
        case .storage: "platform_setup.action.storage"
        case .start, .custom: nil
        }
    }
}
