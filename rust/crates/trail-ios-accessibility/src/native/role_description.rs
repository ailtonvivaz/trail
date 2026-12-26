//! AppKit's own description of a role.

use objc2::rc::Retained;
use objc2_foundation::NSString;
use trail_ios_toolchain::native::pooled;

#[link(name = "AppKit", kind = "framework")]
unsafe extern "C" {
    fn NSAccessibilityRoleDescription(role: *const NSString, subrole: *const NSString) -> *mut NSString;
}

/// The description AppKit gives a role, with a subrole or none, in this process's language.
pub(crate) fn appkit_role_description(role: &str, subrole: Option<&str>) -> Option<String> {
    pooled(|| {
        let role = NSString::from_str(role);
        let subrole = subrole.map(NSString::from_str);
        let subrole_pointer = subrole.as_deref().map_or(std::ptr::null(), std::ptr::from_ref);
        // SAFETY: both arguments are live strings, the subrole may be nil, and the function
        // returns nil or an autoreleased string.
        let description: Option<Retained<NSString>> =
            unsafe { Retained::retain(NSAccessibilityRoleDescription(&*role, subrole_pointer)) };
        description.map(|text| text.to_string())
    })
}

/// The description, unless it is the one AppKit gives this element's own role (with its subrole or
/// none) in this process's language: the host's translator fills that in, the app did not. Those
/// defaults say nothing the role and traits do not (and speak the Mac's language, not the
/// simulator's). Only the element's role counts, so an app that describes a button as "link" keeps
/// it.
pub(crate) fn app_own_role_description(
    value: Option<&str>,
    role: Option<&str>,
    subrole: Option<&str>,
) -> Option<String> {
    let value = value.filter(|value| !value.is_empty())?;
    let Some(role) = role.filter(|role| !role.is_empty()) else { return Some(value.to_owned()) };
    let of_subrole = subrole.and_then(|subrole| appkit_role_description(role, Some(subrole)));
    let of_role = appkit_role_description(role, None);
    let is_default = [of_subrole, of_role].iter().flatten().any(|default| default == value);
    (!is_default).then(|| value.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn appkits_default_description_for_the_elements_role_is_not_the_apps() {
        let button = appkit_role_description("AXButton", None).expect("AppKit describes a button");
        assert_eq!(app_own_role_description(Some(&button), Some("AXButton"), None), None);
        let tab = appkit_role_description("AXRadioButton", Some("AXTabButton")).expect("AppKit describes a tab");
        assert_eq!(app_own_role_description(Some(&tab), Some("AXRadioButton"), Some("AXTabButton")), None);
        assert_eq!(app_own_role_description(Some(""), Some("AXButton"), None), None);
        assert_eq!(app_own_role_description(None, Some("AXButton"), None), None);
    }

    #[test]
    fn a_description_the_app_set_stays_even_when_it_is_another_roles_default() {
        assert_eq!(
            app_own_role_description(Some("Coffee card"), Some("AXGroup"), None),
            Some("Coffee card".to_owned())
        );
        let link = appkit_role_description("AXLink", None).expect("AppKit describes a link");
        assert_eq!(app_own_role_description(Some(&link), Some("AXButton"), None), Some(link));
    }
}
