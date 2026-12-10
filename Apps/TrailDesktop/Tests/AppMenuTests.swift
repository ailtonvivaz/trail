import AppKit
import Testing
@testable import TrailDesktop

@Suite("App menu")
@MainActor
struct AppMenuTests {
    /// The app menu SwiftUI built for this run. The update item is there exactly when the bundle has a
    /// feed and a key (a Debug build has neither; build with `TRAIL_SPARKLE_FEED_URL` and
    /// `TRAIL_SPARKLE_PUBLIC_KEY` set to see it).
    @Test("Check for Updates… follows About whenever the updater is on, and is absent when it is off")
    func checkForUpdatesFollowsAbout() throws {
        let appMenu = try #require(NSApp.mainMenu?.items.first?.submenu)
        let titles = appMenu.items.map(\.title)
        let about = try #require(titles.firstIndex(of: String(localized: "about.title")))
        let checkForUpdates = String(localized: "command.check_for_updates")
        if AppUpdater.shared.isEnabled {
            #expect(titles.indices.contains(about + 1) && titles[about + 1] == checkForUpdates, "app menu: \(titles)")
        } else {
            #expect(!titles.contains(checkForUpdates), "app menu: \(titles)")
        }
    }
}
