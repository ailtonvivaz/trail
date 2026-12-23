import SwiftUI

/// The haptics of Trail Remote, one vocabulary: the
/// outcome of something the person waited for, a key pressed, a gesture that crossed its
/// threshold, a model that snapped in place. Never the touch on the mirror (the picture and the
/// touch trail already answer it). iPad has no Taptic Engine and plays nothing; the meaning is
/// always in the picture too.
enum RemoteFeedback {
    /// A hardware key of the device (Home, Back, Apps).
    static let key = SensoryFeedback.impact(weight: .light)
    /// A gesture recognized by a threshold, before its animation (Full Screen by five fingers held).
    static let gesture = SensoryFeedback.impact(flexibility: .soft)
    /// A QR code read: found, not yet done.
    static let found = SensoryFeedback.impact(weight: .medium)
    /// The 3D model settled in an official placement.
    static let settle = SensoryFeedback.alignment
    /// What the person waited for finished.
    static let success = SensoryFeedback.success
    /// It did not work.
    static let failure = SensoryFeedback.error
    /// An accidental tap/drag on the mirror while an agent holds exclusive control.
    static let blocked = SensoryFeedback.warning
}

private struct RemoteHaptic<Trigger: Equatable>: ViewModifier {
    @Environment(RemoteStore.self) private var store
    let trigger: Trigger
    let feedback: (Trigger, Trigger) -> SensoryFeedback?

    func body(content: Content) -> some View {
        content.sensoryFeedback(trigger: trigger) { old, new in
            // Settings › Haptics; the system's own switch (System Haptics) is honored by SwiftUI.
            store.hapticsEnabled ? feedback(old, new) : nil
        }
    }
}

extension View {
    /// Plays the feedback `feedback` returns for a change of `trigger` (nil plays nothing), unless
    /// the person turned Haptics off in Settings.
    func remoteHaptic<Trigger: Equatable>(
        trigger: Trigger,
        _ feedback: @escaping (Trigger, Trigger) -> SensoryFeedback?
    ) -> some View {
        modifier(RemoteHaptic(trigger: trigger, feedback: feedback))
    }
}
