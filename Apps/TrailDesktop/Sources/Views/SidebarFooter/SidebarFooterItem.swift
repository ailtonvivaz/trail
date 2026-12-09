import Observation
import SwiftUI
import TrailClient

/// A button in the footer (card or stack row).
struct SidebarFooterAction {
    var title: LocalizedStringResource
    var disabled = false
    var run: @MainActor () -> Void
}

/// One pending thing in the sidebar footer. This is the extension point of the shared surface: any
/// feature (onboarding, doctor, What's New) adds its item in `SidebarFooterPending.items` with a
/// `kind` and a `priority`. Priority: running job (0) > failed or blocked setup (1) > setup offer (2)
/// > doctor issue (3) > offers (4). Offers dismiss (persisted); setup and doctor do not.
struct SidebarFooterItem: Identifiable {
    enum Kind { case setup, doctor, offer }

    /// What the row's popover shows (the Settings row for this item); nil: no popover.
    enum Details {
        /// The shared setup row of the platform, in list density.
        case setup(DevicePlatform)
        /// The adb local network advisory.
        case doctor
        /// Remote access blocked by the macOS Local Network permission.
        case remoteLocalNetwork
    }

    var id: String
    var kind: Kind
    var priority: Int
    var symbol: String
    var tint: Color
    var title: LocalizedStringResource
    var detail: Text
    var failed = false
    var progress = PlatformSetupRowContent.Progress.none
    var primary: SidebarFooterAction?
    var secondary: SidebarFooterAction?
    var cancel: (@MainActor () -> Void)?
    var details: Details?

    var dismissible: Bool { kind == .offer }

    var isRunning: Bool {
        switch progress {
        case .none: false
        case .determinate, .indeterminate: true
        }
    }
}

/// Offers the person dismissed, kept across launches (only offers dismiss).
@MainActor
@Observable
final class SidebarFooterDismissals {
    private static let key = "sidebarFooter.dismissedOffers"

    private(set) var ids: Set<String>

    init() {
        ids = Set(UserDefaults.standard.stringArray(forKey: Self.key) ?? [])
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    func dismiss(_ id: String) {
        ids.insert(id)
        UserDefaults.standard.set(ids.sorted(), forKey: Self.key)
    }
}
