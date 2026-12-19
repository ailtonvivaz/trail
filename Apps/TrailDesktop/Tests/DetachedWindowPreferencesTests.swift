import Foundation
import Testing
@testable import TrailDesktop

@MainActor
@Suite("Detached window chrome")
struct DetachedWindowPreferencesTests {
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "DetachedWindowPreferencesTests.\(UUID().uuidString)")!
    }

    @Test("Starts as the window bar that always shows, and keeps the person's choice")
    func roundTrip() {
        let store = defaults()
        let first = DetachedWindowPreferences(defaults: store)
        #expect(first.style == .background)
        #expect(first.behavior == .always)
        first.style = .capsule
        first.behavior = .hides
        let second = DetachedWindowPreferences(defaults: store)
        #expect(second.style == .capsule)
        #expect(second.behavior == .hides)
    }

    @Test("Only the window bar that always shows is opaque; only that bar with hiding restores a background")
    func flags() {
        let cases: [(DetachedWindowStyle, DetachedWindowBehavior, transparent: Bool, restores: Bool, titlebar: Bool)] = [
            (.background, .always, false, false, true),
            (.background, .hides, true, true, true),
            (.capsule, .always, true, false, false),
            (.capsule, .hides, true, false, false),
        ]
        for (style, behavior, transparent, restores, titlebar) in cases {
            let preferences = DetachedWindowPreferences(defaults: defaults())
            preferences.style = style
            preferences.behavior = behavior
            let model = DetachedChromeModel(preferences: preferences)
            #expect(model.transparent == transparent)
            #expect(model.restoresBackground == restores)
            #expect(model.showsTitlebar == titlebar)
        }
    }
}
