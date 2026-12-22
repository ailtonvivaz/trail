//! The pure rules of keyboard focus on the accessibility path. A tap starts focus; it does not
//! finish it: on a loaded machine the field can take well over a frame to become first responder,
//! and keys sent before that go nowhere.

use std::time::Duration;

use super::{IosAccessibilityCandidate, IosAccessibilityFill};

pub struct IosAccessibilityTextFocus;

impl IosAccessibilityTextFocus {
    /// How long a tapped field may take to take focus. Generous: a slow machine is the case.
    pub const DEADLINE: Duration = Duration::from_secs(5);
    pub const POLL: Duration = Duration::from_millis(100);

    /// `UIAccessibilityTraitIsEditing`, bit 21 (`AccessibilityTraitVocabulary`). UIKit sets it only
    /// on the first responder being edited, which is focus even when the software keyboard is not on
    /// screen (VoiceOver, a hardware keyboard).
    pub fn is_editing(traits_raw: Option<u64>) -> bool {
        traits_raw.is_some_and(|traits| traits & (1 << 21) != 0)
    }

    /// The tap is needed only when the field does not have focus yet. Tapping a field that already
    /// has it opens the edit menu, and the next key only dismisses the menu (measured: `type "ab"`
    /// wrote "b", every time). Focus counts only with the keyboard on screen.
    pub fn needs_tap(candidate: &IosAccessibilityCandidate, keyboard_shown: bool) -> bool {
        !(keyboard_shown && candidate.focused == Some(true) && IosAccessibilityFill::is_text_entry(candidate))
    }
}
