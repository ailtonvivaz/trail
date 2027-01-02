//! How an element reads to someone comparing two observations of the screen, and what a platform
//! acts on once the Runtime has resolved it.

use super::{ElementAccessibilityHintExt, contains_rect};
use crate::perception::{PerceptionElement, PerceptionRole};
use crate::screen::{ScreenPoint, ScreenRect};
use crate::text::{composed, non_blank, same, same_option};

/// Text the platform attached to a control as accessibility help, and the process that said it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ElementAccessibilityHint {
    pub text: String,
    pub process_id: i64,
}

/// How an element reads to someone comparing two observations of the screen: what a hit-test
/// returned against what the snapshot held.
#[derive(Debug, Clone)]
pub struct ElementSignature {
    pub role: PerceptionRole,
    /// The platform's own role name (`AXButton`), for an identity check across trees.
    pub platform_role: String,
    pub accessibility_identifier: Option<String>,
    pub label: Option<String>,
    pub value: Option<String>,
    pub frame_in_screen_points: ScreenRect,
}

impl ElementSignature {
    /// No role, name or value of its own: it only holds other elements.
    pub fn is_nameless_wrapper(&self) -> bool {
        self.role == PerceptionRole::Other
            && named(self.label.as_deref()).is_none()
            && named(self.accessibility_identifier.as_deref()).is_none()
            && named(self.value.as_deref()).is_none()
    }
}

impl PartialEq for ElementSignature {
    fn eq(&self, other: &Self) -> bool {
        self.role == other.role
            && same(&self.platform_role, &other.platform_role)
            && same_option(self.accessibility_identifier.as_deref(), other.accessibility_identifier.as_deref())
            && same_option(self.label.as_deref(), other.label.as_deref())
            && same_option(self.value.as_deref(), other.value.as_deref())
            && self.frame_in_screen_points == other.frame_in_screen_points
    }
}

impl From<&PerceptionElement> for ElementSignature {
    fn from(element: &PerceptionElement) -> Self {
        Self {
            role: element.role,
            platform_role: element.platform_role.clone(),
            accessibility_identifier: element.accessibility_identifier.clone(),
            label: element.label.clone(),
            value: element.value.clone(),
            frame_in_screen_points: element.frame_in_screen_points,
        }
    }
}

/// A platform that grounds in the runtime acts on this and never resolves the query again, so the
/// element a snapshot shows and the element a tap reaches are the same one.
#[derive(Debug, Clone, PartialEq)]
pub struct GroundedElement {
    pub element_id: String,
    pub signature: ElementSignature,
    /// Where the platform itself would activate the element; absent when it exposes none.
    pub activation_point_in_screen_points: Option<ScreenPoint>,
    pub enabled: bool,
    pub focused: Option<bool>,
    pub placeholder: Option<String>,
    /// The element's own subtree, in preorder. A hit-test that lands on a child (the text inside a
    /// button) still lands on the element.
    pub descendants: Vec<ElementSignature>,
    /// The element's own ancestors (excluding root application/window containers). A hit-test that
    /// resolves to an accessible wrapper enclosing this element still lands on the element, never
    /// covering it from above.
    pub ancestors: Vec<ElementSignature>,
    /// Whether the snapshot the element was grounded in shows the system keyboard: `true` when it
    /// has a keyboard or a key, `false` when it is complete and has neither, `None` when a limit
    /// cut the snapshot and the keyboard may be in the part left out. Typing asks this instead of
    /// reading the screen a second time.
    pub keyboard_shown: Option<bool>,
    /// Text the platform attached to the control as accessibility help.
    pub accessibility_hint: Option<ElementAccessibilityHint>,
}

fn named(text: Option<&str>) -> Option<&str> {
    text.filter(|t| non_blank(t).is_some())
}

impl GroundedElement {
    /// Whether what a hit-test found at the activation point is this element (or its content).
    ///
    /// Compares the target and its known subtree before considering folded accessibility content.
    pub fn is_hit(&self, occupant: &ElementSignature, accessibility_process_id: Option<i64>) -> bool {
        if self.signature == *occupant || Self::same_identity(&self.signature, occupant) {
            return true;
        }
        let is_part = |part: &ElementSignature| {
            part.frame_in_screen_points == occupant.frame_in_screen_points
                && (part == occupant || Self::same_identity(part, occupant))
        };
        if self.descendants.iter().any(is_part) || self.ancestors.iter().any(is_part) {
            return true;
        }
        if Self::is_content_part(occupant, &self.signature) {
            return true;
        }
        if let Some(hint) = &self.accessibility_hint
            && hint.process_id > 0
            && Some(hint.process_id) == accessibility_process_id
            && named(occupant.accessibility_identifier.as_deref()).is_none()
            && hint.matches(occupant, &self.signature)
        {
            return true;
        }
        // A nameless accessibility wrapper can describe the same box. An identified sibling, a
        // sheet or a different control can occupy that exact box too.
        occupant.is_nameless_wrapper()
            && Self::intersection_over_union(&self.signature.frame_in_screen_points, &occupant.frame_in_screen_points)
                >= 0.5
    }

    /// Whether `occupant` is one of the containers the element is in, known by a name of its own:
    /// boxes without one look alike, whatever they are.
    pub(crate) fn has_named_ancestor(&self, occupant: &ElementSignature) -> bool {
        let is_named =
            named(occupant.accessibility_identifier.as_deref()).or(named(occupant.label.as_deref())).is_some();
        is_named && self.ancestors.iter().any(|ancestor| Self::same_identity(ancestor, occupant))
    }

    /// Whether `part` lies wholly inside the element.
    pub fn holds(&self, part: &ScreenRect) -> bool {
        contains_rect(&self.signature.frame_in_screen_points, part)
    }

    /// A text or image lying inside the element is its own content (a cell's title, a button's
    /// icon), even when the tree read leaves the element's parts out: it takes no touch, so the tap
    /// reaches the element. A text counts only when the element's label says it (a whole element's
    /// label is its parts' text): a toast's label over a cell is not the cell's and covers it. Any
    /// image inside counts. Anything interactive, or reaching outside the element, still covers it.
    pub(crate) fn is_content_part(occupant: &ElementSignature, element: &ElementSignature) -> bool {
        if !contains_rect(&element.frame_in_screen_points, &occupant.frame_in_screen_points) {
            return false;
        }
        match occupant.role {
            PerceptionRole::Text => {
                let Some(text) = named(occupant.label.as_deref()).or_else(|| named(occupant.value.as_deref())) else {
                    return false;
                };
                named(element.label.as_deref()).is_some_and(|label| folded(label).contains(&folded(text)))
            }
            // An icon-only button's image is named by its symbol ("chevron.backward"), not by the
            // button's label, and sits on the activation point: any image inside counts.
            PerceptionRole::Image => true,
            _ => false,
        }
    }

    pub fn same_identity(a: &ElementSignature, b: &ElementSignature) -> bool {
        if let (Some(identifier), Some(other)) =
            (named(a.accessibility_identifier.as_deref()), named(b.accessibility_identifier.as_deref()))
        {
            return same(identifier, other);
        }
        if let (Some(label), Some(other)) = (named(a.label.as_deref()), named(b.label.as_deref())) {
            return same(label, other) && same(&a.platform_role, &b.platform_role);
        }
        false
    }

    pub fn intersection_over_union(a: &ScreenRect, b: &ScreenRect) -> f64 {
        let left = a.x.max(b.x);
        let top = a.y.max(b.y);
        let right = (a.x + a.width).min(b.x + b.width);
        let bottom = (a.y + a.height).min(b.y + b.height);
        if !(right > left && bottom > top) {
            return 0.0;
        }
        let intersection = (right - left) * (bottom - top);
        let union = a.width * a.height + b.width * b.height - intersection;
        if union > 0.0 { intersection / union } else { 0.0 }
    }
}

/// Case-insensitive, canonically composed form for containment.
fn folded(text: &str) -> String {
    composed(text).chars().flat_map(char::to_lowercase).collect()
}

/// Who resolves an element-scoped action against the screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ElementGrounding {
    /// The platform resolves the query on its own surface (Android's Runner does it on device).
    Platform,
    /// The Runtime resolves it against the Perception snapshot and hands the platform a
    /// `GroundedElement`: Perception and input read the same tree (iOS, host accessibility tree).
    Runtime,
}
