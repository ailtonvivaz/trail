//! What changed between two reads of a screen, for the settle's diagnostics: whether anything but
//! geometry changed, and how far the elements that only moved went.
//!
//! A settle restarts its quiet window on any change of the semantic fingerprint, and the
//! fingerprint counts half a point of movement. A spring animation's tail moves elements a point or
//! two for a few hundred milliseconds; this tells such a restart from a real one without deciding
//! anything.

use std::collections::HashMap;

use crate::perception::{PerceptionElement, PerceptionSnapshot};
use crate::text::{same, same_option};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SemanticTransitionShape {
    /// Elements appeared or left, or an element's role, identity, text, value or state changed.
    pub structural: bool,
    /// The largest move of an element's origin or size, in screen points, over the elements present
    /// in both reads (paired by stable identity). Zero when nothing moved.
    pub maximum_displacement: f64,
    /// Elements whose frame changed.
    pub moved_count: usize,
}

impl SemanticTransitionShape {
    pub fn between(old: &PerceptionSnapshot, new: &PerceptionSnapshot) -> Self {
        let mut structural = old.elements.len() != new.elements.len()
            || old.application_id != new.application_id
            || old.geometry != new.geometry;
        let old_by_id: HashMap<&str, &PerceptionElement> = old
            .elements
            .iter()
            .map(|e| (e.stable_id.as_str(), e))
            .collect();
        let mut maximum: f64 = 0.0;
        let mut moved_count = 0;
        for element in &new.elements {
            let Some(previous) = old_by_id.get(element.stable_id.as_str()) else {
                structural = true;
                continue;
            };
            if !same_content(previous, element) {
                structural = true;
            }
            let a = previous.frame_in_screen_points;
            let b = element.frame_in_screen_points;
            let movement = (a.x - b.x)
                .abs()
                .max((a.y - b.y).abs())
                .max((a.width - b.width).abs())
                .max((a.height - b.height).abs());
            if movement > 0.0 {
                moved_count += 1;
                maximum = maximum.max(movement);
            }
        }
        Self {
            structural,
            maximum_displacement: maximum,
            moved_count,
        }
    }
}

fn same_content(a: &PerceptionElement, b: &PerceptionElement) -> bool {
    let text = |a: &Option<String>, b: &Option<String>| same_option(a.as_deref(), b.as_deref());
    a.depth == b.depth
        && a.role == b.role
        && same(&a.platform_role, &b.platform_role)
        && text(&a.accessibility_identifier, &b.accessibility_identifier)
        && text(&a.label, &b.label)
        && text(&a.title, &b.title)
        && text(&a.value, &b.value)
        && text(&a.placeholder, &b.placeholder)
        && a.enabled == b.enabled
        && a.focused == b.focused
        && a.selected == b.selected
        && a.checked == b.checked
}
