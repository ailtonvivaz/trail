//! What an element query or target names on a screen, whether a touch would reach it, and the
//! input actions, requests and receipts.

mod coverage_rule;
mod digitizer_contact_identifiers;
mod directed_text_field;
mod element_query;
mod element_text_matching;
mod fingertip_layout;
mod grounded_element;
mod input_connection;
mod input_models;
mod multi_touch_gesture;
mod screen_cover_age;
mod screen_edges;
mod screen_reader_state;
mod screen_reader_touch;
mod tap_hit_test;
mod tolerant_element_regrounding;
mod typed_field_reading;

pub use coverage_rule::*;
pub use digitizer_contact_identifiers::*;
pub use directed_text_field::*;
pub use element_query::*;
pub use element_text_matching::*;
pub use fingertip_layout::*;
pub use grounded_element::*;
pub use input_connection::*;
pub use input_models::*;
pub use multi_touch_gesture::*;
pub use screen_cover_age::*;
pub use screen_edges::*;
pub use screen_reader_state::*;
pub use screen_reader_touch::*;
pub use tap_hit_test::*;
pub use tolerant_element_regrounding::*;
pub use typed_field_reading::*;

use crate::screen::ScreenRect;

/// `part` is not empty and lies wholly inside `frame`.
pub(crate) fn contains_rect(frame: &ScreenRect, part: &ScreenRect) -> bool {
    !part.is_empty()
        && part.x >= frame.x
        && part.y >= frame.y
        && part.x + part.width <= frame.x + frame.width
        && part.y + part.height <= frame.y + frame.height
}

/// React Native can expose the subtitle as a separate static-text hit while the button's navigation
/// entry carries it only as accessibility help. Require an exact, contained hit.
pub(crate) trait ElementAccessibilityHintExt {
    fn matches(&self, occupant: &ElementSignature, element: &ElementSignature) -> bool;
}

impl ElementAccessibilityHintExt for ElementAccessibilityHint {
    fn matches(&self, occupant: &ElementSignature, element: &ElementSignature) -> bool {
        use crate::perception::PerceptionRole;
        use crate::text::{non_blank, same};
        let named = |t: &&str| non_blank(t).is_some();
        let Some(hint) = Some(self.text.as_str()).filter(named) else {
            return false;
        };
        if element.role != PerceptionRole::Button || occupant.role != PerceptionRole::Text {
            return false;
        }
        occupant
            .label
            .as_deref()
            .filter(named)
            .or_else(|| occupant.value.as_deref().filter(named))
            .is_some_and(|t| same(t, hint))
            && contains_rect(&element.frame_in_screen_points, &occupant.frame_in_screen_points)
    }
}
