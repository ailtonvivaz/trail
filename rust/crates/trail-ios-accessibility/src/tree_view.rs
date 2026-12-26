//! Which accessibility tree a read asks the guest for.

use trail_runtime::ScreenRect;

use crate::text::same;

/// The guest answers the same traversal differently by the client a request says it comes from
/// (`AXPTranslatorRequest.clientType`). Measured (iPhone 17 Pro, iOS 27.2) on a React Native app,
/// a SwiftUI sample, Settings (UIKit) and Maps: the assistive tree (client type 0) left whole
/// branches out, and probing a 44-pt grid for them cost 80-90 % of a read and recovered nothing
/// the snapshot kept; Maps' map buttons were missing even with the probes. The automation tree
/// (client type 2, XCTest's; AXe v2.0.4, MIT, sends it) vends every element by plain traversal: on
/// those four screens it held every element the probed assistive read did, and more.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosAccessibilityTreeView {
    /// What VoiceOver is given. The accessibility inspector and audit read this one: their
    /// subject is what an assistive technology announces. Children the guest vends only by
    /// index are recovered by hit-testing a grid.
    Assistive,
    /// What XCTest is given. The Perception reads this one (snapshot, targeting, waits): the
    /// agent acts on the app as a person does, and needs every element a person can touch.
    Automation,
}

/// Roles that are one element to a person, whatever they are drawn with: a control. The
/// automation tree also vends their parts (a button's label text and icon, a cell's chevron, a
/// React Native `Text` inside another); the assistive tree, like VoiceOver, vends the element
/// alone. Under one of these, only controls are part of the screen (a link inside text, a close
/// button inside a card button); the parts are walked through but not kept. One thing to target
/// per element, and a hit-test on any part answers it.
///
/// Text inputs are controls: the controls a field holds (Settings' search field holds the Dictate
/// button) are kept, the text it draws is not.
const CONTROL_ROLES: [&str; 16] = [
    "AXButton",
    "AXLink",
    "AXRadioButton",
    "AXCheckBox",
    "AXSwitch",
    "AXToggle",
    "AXPopUpButton",
    "AXMenuButton",
    "AXMenuItem",
    "AXSlider",
    "AXIncrementor",
    "AXTextField",
    "AXSecureTextField",
    "AXSearchField",
    "AXTextArea",
    "AXComboBox",
];

/// Besides the controls, text read as one thing. An image is not one: it may hold what it shows
/// (the Maps map holds its place labels).
const WHOLE_TEXT_ROLES: [&str; 2] = ["AXStaticText", "AXHeading"];

/// The facts that decide whether an element under a whole one is kept.
#[derive(Debug, Clone, Copy, Default)]
pub struct IosAccessibilityWholeContext<'a> {
    /// The element hangs (at any depth) under an element that is one thing.
    pub inside_whole: bool,
    /// The label of that element.
    pub whole_label: Option<&'a str>,
    /// Whether that element carries an identifier.
    pub whole_identified: bool,
}

/// An element and the boxes around it, for telling a scroll indicator from a slider.
#[derive(Debug, Clone, Copy, Default)]
pub struct IosAccessibilitySliderPlace<'a> {
    pub role: Option<&'a str>,
    pub identifier: Option<&'a str>,
    pub frame: Option<ScreenRect>,
    pub parent_role: Option<&'a str>,
    pub parent_frame: Option<ScreenRect>,
    /// The box the parent's children other than sliders fill.
    pub content_frame: Option<ScreenRect>,
}

impl IosAccessibilityTreeView {
    /// The client type the read's requests are sent as; `None` keeps the translator's own.
    pub fn client_type(self) -> Option<i64> {
        match self {
            Self::Assistive => None,
            Self::Automation => Some(2),
        }
    }

    /// Whether children missing from the tree are looked for by hit-testing a grid.
    pub fn recovers_children_by_probing(self) -> bool {
        self == Self::Assistive
    }

    /// Whether the automation view probes one container for children it does not vend. A web
    /// view's content lives in WebKit's WebContent process, and the automation traversal stops
    /// at an empty container (Safari's `WebView` group, iOS 27.2: no children, the page only by
    /// hit-test). Only a container with no children at all, at least a tenth of the screen: a
    /// probe grid on every group is what made the assistive read slow.
    pub fn probes_empty_container(
        self,
        role: Option<&str>,
        child_count: usize,
        frame: ScreenRect,
        viewport: ScreenRect,
    ) -> bool {
        if !(self == Self::Automation
            && child_count == 0
            && matches!(role, Some("AXGroup" | "AXScrollArea" | "AXWebArea")))
        {
            return false;
        }
        let visible_width = (frame.x + frame.width).min(viewport.x + viewport.width) - frame.x.max(viewport.x);
        let visible_height = (frame.y + frame.height).min(viewport.y + viewport.height) - frame.y.max(viewport.y);
        visible_width > 0.0
            && visible_height > 0.0
            && visible_width * visible_height >= viewport.width * viewport.height / 10.0
    }

    /// Whether an element of `role` is kept. A control that repeats the whole's label is the same
    /// control drawn twice (a Maps tile button holding its own button) and would make the label
    /// ambiguous: it is a part, unless it alone carries an identifier (a React Native `testID` on
    /// the inner `Pressable`). Assistive reads keep everything.
    pub fn keeps(
        self,
        role: Option<&str>,
        label: Option<&str>,
        identifier: Option<&str>,
        context: IosAccessibilityWholeContext<'_>,
    ) -> bool {
        if self == Self::Assistive || !context.inside_whole {
            return true;
        }
        if !CONTROL_ROLES.contains(&role.unwrap_or_default()) {
            return false;
        }
        let Some(label) = label.filter(|label| !label.is_empty()) else { return true };
        if !context.whole_label.is_some_and(|whole| same(label, whole)) {
            return true;
        }
        identifier.is_some_and(|identifier| !identifier.is_empty()) && !context.whole_identified
    }

    /// Whether the elements under one of `role` are inside a whole element.
    pub fn makes_whole_role(self, role: Option<&str>) -> bool {
        let role = role.unwrap_or_default();
        self == Self::Automation && (CONTROL_ROLES.contains(&role) || WHOLE_TEXT_ROLES.contains(&role))
    }

    /// Whether an element with `role` and `label` is a whole element whose non-control children
    /// are redundant parts. An unnamed button wrapper carries no label of its own to represent its
    /// children, so its text and heading descendants stay visible. The same holds for an unnamed
    /// static text or heading: a React Native screen can vend its whole content under one
    /// full-screen `AXStaticText` with no label, which would otherwise hide every text on it.
    pub fn makes_whole(self, role: Option<&str>, label: Option<&str>) -> bool {
        if !self.makes_whole_role(role) {
            return false;
        }
        if matches!(role, Some("AXButton" | "AXStaticText" | "AXHeading")) {
            return label.is_some_and(|label| !label.trim().is_empty());
        }
        true
    }

    /// Whether an element is a scroll indicator, left out of the automation view. A scrolling
    /// container vends its indicators as sliders ("Horizontal scroll bar, 1 page"); they even
    /// carry the adjustable trait, and the container itself may read as a plain group (Settings,
    /// the Maps sheet), so only their place tells them from a real slider: thin, most of the
    /// parent long (inset at both ends), against its trailing (or, right to left, leading) or
    /// bottom edge, and, under a plain group, the parent many times thicker than the bar (a
    /// slider in its own row is not). Measured: Maps 29 pt wide, 56-89 % of the parent's height,
    /// 3 pt from its edge; Settings 30 pt, 80 %; a React Native app 30 pt high, 86 % of the width,
    /// 3 pt from the bottom; a carousel 30 pt in a 72 pt scroll area, and with the keyboard up the
    /// same area reads 372 pt high while the bar stays at the bottom of its 72 pt of cards. Nobody
    /// acts on them, and the assistive tree leaves them out. Known limit: an unnamed real slider
    /// flush with the bottom of a much thicker plain group (a scrubber with no identifier) reads
    /// as an indicator.
    pub fn is_scroll_indicator(self, place: IosAccessibilitySliderPlace<'_>) -> bool {
        if self != Self::Automation || place.role != Some("AXSlider") {
            return false;
        }
        let (Some(frame), Some(parent)) = (place.frame, place.parent_frame) else { return false };
        // The app named it (a player's scrubber with a testID): the system's indicators carry no
        // identifier, so it is a real slider wherever it sits.
        if place.identifier.is_some_and(|identifier| !identifier.is_empty()) {
            return false;
        }
        const EDGE: f64 = 8.0;
        const THICKNESS: f64 = 44.0;
        // A declared scroll area may be a thin carousel (72 pt high) and inset its bar under a
        // header (Maps' sheet: 56 % of its height); a plain group must be many times thicker than
        // the bar and the bar most of its length.
        let in_scroll_area = place.parent_role == Some("AXScrollArea");
        let length = if in_scroll_area { 0.5 } else { 0.6 };
        let parent_thickness = if in_scroll_area { 1.0 } else { 4.0 };
        // The edge is the parent's or, when it reports a frame past its content, the content's.
        let edges = [Some(parent), place.content_frame];
        let vertical = frame.width <= THICKNESS
            && parent.width >= frame.width * parent_thickness
            && frame.height >= parent.height * length
            && edges.iter().flatten().any(|bounds| {
                ((frame.x + frame.width) - (bounds.x + bounds.width)).abs() <= EDGE
                    || (frame.x - bounds.x).abs() <= EDGE
            });
        let horizontal = frame.height <= THICKNESS
            && parent.height >= frame.height * parent_thickness
            && frame.width >= parent.width * length
            && edges
                .iter()
                .flatten()
                .any(|bounds| ((frame.y + frame.height) - (bounds.y + bounds.height)).abs() <= EDGE);
        vertical || horizontal
    }
}

#[cfg(test)]
#[path = "tree_view_tests.rs"]
mod tests;
