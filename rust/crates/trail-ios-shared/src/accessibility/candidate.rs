use trail_runtime::{ScreenGeometry, ScreenPoint, ScreenRect};

/// One element as the accessibility tree reports it, reduced to what targeting needs.
///
/// Deliberately not an `AccessibilityNode`: the tree arrives through this seam so the simulator and
/// the physical-device providers share one targeting vocabulary.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct IosAccessibilityCandidate {
    /// The raw platform role, e.g. `AXButton`, `AXCheckBox`.
    pub role: Option<String>,
    pub subrole: Option<String>,
    pub label: Option<String>,
    pub identifier: Option<String>,
    pub value: Option<String>,
    pub frame_in_screen_points: Option<ScreenRect>,
    /// Where UIKit itself would tap. Absent for an element that exposes none.
    pub activation_point_in_screen_points: Option<ScreenPoint>,
    pub enabled: Option<bool>,
    /// What an empty field shows. Some fields report it as their value while empty.
    pub placeholder: Option<String>,
    /// Secure text entry. Its value is never read (it is `None` here).
    pub secure: bool,
    /// `AXFocused`: the element has keyboard focus. For a text field, keys land in it.
    pub focused: Option<bool>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct IosAccessibilitySurface {
    pub geometry: ScreenGeometry,
    pub candidates: Vec<IosAccessibilityCandidate>,
}
