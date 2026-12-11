import Foundation

#if os(macOS)
import AppKit
#endif

/// Platform haptic cues for shared canvas controls.
enum PlatformHaptics {
    /// Fires a double pulse on macOS Force Touch trackpads synchronized with the two shake beats
    /// when the person accidentally clicks or drags a mirror controlled by an agent.
    ///
    /// On iOS, Trail Remote drives UIKit haptics via `.remoteHaptic(trigger:)` on `nudgeCount`.
    @MainActor
    static func playBlockedControlNudge() -> Task<Void, Never>? {
        #if os(macOS)
        return Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(55))
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                try await Task.sleep(for: .milliseconds(75))
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            } catch {
                // Cancelled by a newer blocked press or teardown.
            }
        }
        #else
        return nil
        #endif
    }
}
