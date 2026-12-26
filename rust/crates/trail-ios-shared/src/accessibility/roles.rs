//! The one mapping from an accessibility role to Trail's canonical role, for Perception and for the
//! role filter of a target alike: a role the snapshot shows is the role a query matches.

use trail_runtime::PerceptionRole;

pub struct IosAccessibilityRoles;

impl IosAccessibilityRoles {
    pub const SECURE_TEXT_FIELD_TRAIT_BIT: u64 = 1 << 24;
    /// `UIAccessibilityTraitKeyboardKey`. Keys of the software keyboard carry it; the keyboard is
    /// part of the app's own tree (same process).
    pub const KEYBOARD_KEY_TRAIT_BIT: u64 = 1 << 5;
    /// `UIAccessibilityTraitLink`: SwiftUI `Link` is an `AXButton` that carries it.
    pub const LINK_TRAIT_BIT: u64 = 1 << 1;
    /// `UIAccessibilityTraitUpdatesFrequently`: what an activity or progress indicator reports as an
    /// `AXGenericElement` with no role description.
    pub const UPDATES_FREQUENTLY_TRAIT_BIT: u64 = 1 << 9;

    /// The trait-driven part of the mapping, as a pure function over a base role and the traits:
    /// what the simulator (AX role strings) and the physical device (`XCUIElementType`) both apply
    /// after choosing a base role. Secure fields take precedence over other traits.
    ///
    /// `is_secure_text_field`: the element is a secure text field by subrole.
    /// `is_generic_element`: the platform role is the generic container (`AXGenericElement`,
    /// `XCUIElementType.other`); only that role becomes a progress indicator by trait.
    pub fn applying_traits(
        base: PerceptionRole,
        is_secure_text_field: bool,
        is_generic_element: bool,
        traits_raw: Option<u64>,
    ) -> PerceptionRole {
        let carries = |bit: u64| traits_raw.unwrap_or(0) & bit != 0;
        if base == PerceptionRole::SecureTextField || is_secure_text_field || carries(Self::SECURE_TEXT_FIELD_TRAIT_BIT)
        {
            return PerceptionRole::SecureTextField;
        }
        if carries(Self::KEYBOARD_KEY_TRAIT_BIT) {
            return PerceptionRole::Key;
        }
        if base == PerceptionRole::Button && carries(Self::LINK_TRAIT_BIT) {
            return PerceptionRole::Link;
        }
        if is_generic_element && carries(Self::UPDATES_FREQUENTLY_TRAIT_BIT) {
            return PerceptionRole::ProgressIndicator;
        }
        base
    }

    pub fn canonical(role: Option<&str>, subrole: Option<&str>, traits_raw: Option<u64>) -> PerceptionRole {
        Self::applying_traits(
            Self::base(role),
            subrole == Some("AXSecureTextField"),
            role == Some("AXGenericElement"),
            traits_raw,
        )
    }

    /// The role before any trait or subrole is considered.
    fn base(role: Option<&str>) -> PerceptionRole {
        use PerceptionRole as Role;
        match role.unwrap_or_default() {
            "AXApplication" => Role::Application,
            "AXWindow" => Role::Window,
            "AXButton" => Role::Button,
            "AXStaticText" | "AXHeading" => Role::Text,
            "AXTextField" => Role::TextField,
            "AXSecureTextField" => Role::SecureTextField,
            "AXTextArea" => Role::TextArea,
            "AXSearchField" => Role::SearchField,
            "AXCheckBox" | "AXSwitch" | "AXToggle" => Role::Switch,
            "AXSlider" => Role::Slider,
            "AXLink" => Role::Link,
            "AXImage" => Role::Image,
            "AXList" | "AXTable" | "AXOutline" | "AXCollection" => Role::List,
            "AXCell" | "AXRow" => Role::ListItem,
            "AXScrollArea" => Role::ScrollView,
            "AXTabGroup" => Role::TabBar,
            "AXRadioButton" | "AXTabButton" => Role::Tab,
            "AXPopUpButton" | "AXComboBox" | "AXPicker" => Role::Picker,
            "AXProgressIndicator" | "AXBusyIndicator" => Role::ProgressIndicator,
            "AXMenu" => Role::Menu,
            "AXMenuItem" => Role::MenuItem,
            "AXKeyboard" => Role::Keyboard,
            "AXKey" => Role::Key,
            _ => Role::Other,
        }
    }
}
