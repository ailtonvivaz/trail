import Foundation

#if canImport(AppKit)
    import AppKit
#endif

/// Timings that come from the platform instead of from Trail.
public enum PlatformTiming {
    /// The longest gap between two activations that still counts as a double one (a double Home
    /// opens the App Switcher). The Mac follows the user's double-click setting.
    @MainActor public static var doubleActivationInterval: TimeInterval {
        #if os(macOS)
            NSEvent.doubleClickInterval
        #else
            0.35
        #endif
    }
}
