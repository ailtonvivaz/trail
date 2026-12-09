import Foundation

/// The pure rules of keyboard focus on the accessibility path, shared by the simulator and the physical
/// iPhone. A tap starts focus; it does not finish it: on a loaded machine the field can take well over a
/// frame to become first responder, and keys sent before that go nowhere.
public enum IOSAccessibilityTextFocus {
    /// How long a tapped field may take to take focus. Generous: a slow machine is the case.
    public static let deadlineNanoseconds: UInt64 = 5_000_000_000
    public static let pollNanoseconds: UInt64 = 100_000_000

    /// `UIAccessibilityTraitIsEditing`, bit 21 (`AccessibilityTraitVocabulary`). UIKit sets it only on the
    /// first responder being edited, which is focus even when the software keyboard is not on screen
    /// (VoiceOver, a hardware keyboard).
    public static func isEditing(_ traitsRaw: UInt64?) -> Bool {
        guard let traitsRaw else { return false }
        return traitsRaw & (1 << 21) != 0
    }

    /// The tap is needed only when the field does not have focus yet. Tapping a field that already has it
    /// opens the edit menu, and the next key only dismisses the menu (measured: `type "ab"`
    /// wrote "b", every time). Focus counts only with the keyboard on screen.
    public static func needsTap(_ candidate: IOSAccessibilityCandidate, keyboardShown: Bool) -> Bool {
        !(keyboardShown && candidate.focused == true && IOSAccessibilityFill.isTextEntry(candidate))
    }
}
