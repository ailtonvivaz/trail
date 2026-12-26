//! Heading and check state decoded from what AXPTranslator already returns for an element.
//!
//! Nothing here asks the guest for anything new: `AXRole`, `AXSubrole` and `AXTraits` are read for
//! every node anyway, and `AXValue` is the value the tree already reads when it is proven safe. A
//! flag stays `None` when the element gives no evidence either way, so "not observed" is never
//! confused with "observed false".

use trail_tools::accessibility_limits;

/// The element's `AXValue` as the platform handed it over.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum IosAccessibilityRawValue<'a> {
    /// A number or a boolean.
    Number(f64),
    Text(&'a str),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosAccessibilitySemanticFlags {
    pub heading: Option<bool>,
    pub checkable: Option<bool>,
    pub checked: Option<bool>,
}

impl IosAccessibilitySemanticFlags {
    /// Roles UIKit reports for a two-state control. `AXRadioButton` is left out on purpose: iOS uses
    /// it for segments and tabs, whose state is already `selected`, not a check.
    pub const CHECKABLE_ROLES: [&'static str; 3] = ["AXCheckBox", "AXSwitch", "AXToggle"];

    pub fn read(
        role: Option<&str>,
        subrole: Option<&str>,
        traits_raw: Option<u64>,
        raw_value: Option<IosAccessibilityRawValue<'_>>,
    ) -> Self {
        let heading_role = role == Some("AXHeading");
        let checkable_role = [role, subrole].into_iter().flatten().any(|role| Self::CHECKABLE_ROLES.contains(&role));
        let (heading, checkable) = match traits_raw {
            Some(traits) => (
                Some(heading_role || traits & accessibility_limits::HEADER_TRAIT_BIT != 0),
                Some(checkable_role || traits & accessibility_limits::TOGGLE_BUTTON_TRAIT_BIT != 0),
            ),
            None => (heading_role.then_some(true), checkable_role.then_some(true)),
        };
        let checked = if checkable == Some(true) { Self::check_state(raw_value) } else { None };
        Self { heading, checkable, checked }
    }

    /// A switch or check box answers `AXValue` with 1 or 0. Anything else is not a check state this
    /// code has seen, so it stays unobserved instead of being guessed.
    pub fn check_state(value: Option<IosAccessibilityRawValue<'_>>) -> Option<bool> {
        match value? {
            // The integer value of a number drops its fraction.
            IosAccessibilityRawValue::Number(number) => match number as i64 {
                0 => Some(false),
                1 => Some(true),
                _ => None,
            },
            IosAccessibilityRawValue::Text("0") => Some(false),
            IosAccessibilityRawValue::Text("1") => Some(true),
            IosAccessibilityRawValue::Text(_) => None,
        }
    }
}
