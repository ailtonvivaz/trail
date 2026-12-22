//! The deterministic, agent-facing projection of the canonical perception snapshot.
//!
//! The canonical snapshot remains the source of truth for grounding. This projector removes
//! low-signal scaffolding, keeps only what is on screen (the rest becomes `offscreen` hints with no
//! element), cuts long text with a mark, and bounds element/byte volume. `truncated` means a budget
//! cut useful content, never that scaffolding (or the system keyboard, see `keyboard_visible`) was
//! filtered on purpose.

use std::collections::{HashMap, HashSet};

use serde::Serialize;

use super::*;
use crate::input::{
    AgentTextClip, CoverageRule, ElementQueryResolver, KeyboardCandidate, positions_by_id,
};
use crate::screen::{ScreenPoint, ScreenRect};
use crate::text::{is_blank_scalar, non_blank, trimmed};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AgentPerceptionBudget {
    pub maximum_elements: usize,
    pub maximum_encoded_bytes: usize,
    pub maximum_text_characters: usize,
}

impl AgentPerceptionBudget {
    /// Panics when a limit leaves no room for anything: budgets are written in the source.
    pub fn new(
        maximum_elements: usize,
        maximum_encoded_bytes: usize,
        maximum_text_characters: usize,
    ) -> Self {
        assert!(maximum_elements > 0, "an element budget holds at least one");
        assert!(maximum_encoded_bytes > 0, "a byte budget is positive");
        assert!(maximum_text_characters > 1, "cut text keeps a character");
        Self {
            maximum_elements,
            maximum_encoded_bytes,
            maximum_text_characters,
        }
    }
}

impl Default for AgentPerceptionBudget {
    fn default() -> Self {
        Self::new(128, 24 * 1_024, AgentTextClip::MAXIMUM_CHARACTERS)
    }
}

/// Truncation reasons this projection adds after the source's own (`source:<reason>`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AgentTruncationCause {
    /// More useful on-screen elements than `maximum_elements`.
    ElementBudget,
    /// The encoded snapshot would exceed `maximum_encoded_bytes`.
    ByteBudget,
}

impl AgentTruncationCause {
    pub const ALL: [Self; 2] = [Self::ElementBudget, Self::ByteBudget];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ElementBudget => "element_budget",
            Self::ByteBudget => "byte_budget",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Placement {
    OnScreen,
    Offscreen(PerceptionOffscreenSide),
    /// A degenerate frame (zero width or height) has no center to place.
    Unplaceable,
}

/// Slack, in points, around the viewport for a center that only rounding puts outside it. A wider
/// tolerance (1%, about 9 pt on a phone) would count a row whose center lay past the bottom edge,
/// under the tab bar, as on screen; the tap there lands outside the screen (seen with
/// `multi-touch.entry` at y 850-902 on an 874 pt screen, center y = 1.002).
const ON_SCREEN_SLACK_POINTS: f64 = 0.5;

const KEYBOARD_CONTROL_IDENTIFIERS: [&str; 8] = [
    "shift",
    "return",
    "delete",
    "dictation",
    "emoji",
    "space",
    "more",
    "globe",
];

fn is_interactive(role: PerceptionRole) -> bool {
    use PerceptionRole::*;
    matches!(
        role,
        Button
            | TextField
            | SecureTextField
            | TextArea
            | Switch
            | Slider
            | Link
            | Tab
            | SearchField
            | Picker
            | Key
            | MenuItem
    )
}

#[derive(Debug, Clone, Default)]
pub struct AgentPerceptionProjector {
    budget: AgentPerceptionBudget,
    layers: HashSet<PerceptionLayer>,
}

impl AgentPerceptionProjector {
    /// Labels listed per off-screen side, so the hint stays frugal.
    pub const MAXIMUM_OFFSCREEN_LABELS: usize = 5;
    /// Hex digits of the canonical identity an agent projection carries: a display handle, unique on
    /// any one screen, never a selector.
    pub const AGENT_STABLE_ID_HEX_DIGITS: usize = 16;

    pub fn new(budget: AgentPerceptionBudget, layers: HashSet<PerceptionLayer>) -> Self {
        Self { budget, layers }
    }

    pub fn project(&self, source: &PerceptionSnapshot) -> PerceptionSnapshot {
        let viewport = source.geometry.viewport_in_screen_points;
        let mut on_screen: Vec<&PerceptionElement> = Vec::new();
        let mut offscreen = OffscreenCollector::new(self.budget.maximum_text_characters);
        // The system keyboard is ambient state, not content: its keys would spend the element budget
        // on letters. They leave `elements` and the off-screen hints, and `keyboard_visible` says
        // the keyboard is up. The `keyboard` layer keeps its keys as elements; `offscreen` keeps
        // what lies past the viewport as elements that say their side, instead of the summary line.
        let keyboard = Self::system_keyboard_element_ids(&source.elements);
        let keyboard_visible = Self::keyboard_visible_with(source, &keyboard);
        let keeps_keyboard = self.layers.contains(&PerceptionLayer::Keyboard);
        let mut sides: HashMap<&str, PerceptionOffscreenSide> = HashMap::new();
        for element in &source.elements {
            if !(is_useful(element)
                && (keeps_keyboard || !keyboard.contains(element.element_id.as_str())))
            {
                continue;
            }
            match Self::placement(&element.frame_in_screen_points, &viewport) {
                Placement::OnScreen => on_screen.push(element),
                Placement::Offscreen(side) => {
                    if self.layers.contains(&PerceptionLayer::Offscreen) {
                        sides.insert(&element.element_id, side);
                        on_screen.push(element);
                    } else {
                        offscreen.add(element, side);
                    }
                }
                Placement::Unplaceable => {}
            }
        }
        // What blocks each control's tap, by the tap's own rule, read on the whole source, for the
        // candidates only (a cover scan per control would grow with the whole tree).
        let candidates = on_screen.iter().map(|e| e.element_id.as_str()).collect();
        let covers = ElementQueryResolver::covers(source, &candidates);
        let shaped = |element: &PerceptionElement, index: usize| {
            let covered_by = (!keyboard.contains(element.element_id.as_str()))
                .then(|| covers.get(&element.element_id).cloned())
                .flatten();
            self.compact(
                element,
                index,
                sides.get(element.element_id.as_str()).copied(),
                covered_by,
            )
        };
        let hints = offscreen.hints();

        // One entry per distinct useful element, in document order.
        let mut seen = HashSet::new();
        let distinct: Vec<&PerceptionElement> = on_screen
            .iter()
            .copied()
            .filter(|e| seen.insert(deduplication_key(e)))
            .collect();
        // When everything fits nothing moves. When it does not, controls go in first and the rest
        // fills what is left, so a long run of repeated cells (a grid's 600 cells ahead of its
        // Continue button, measured on a production Android app) cannot push the screen's actions
        // out. The order is structural (the platform role), never the elements' text; the output
        // keeps document order either way.
        let priority = (0..distinct.len())
            .filter(|&p| Self::is_priority(distinct[p]))
            .chain((0..distinct.len()).filter(|&p| !Self::is_priority(distinct[p])));
        let mut chosen: Vec<usize> = Vec::new();
        let mut causes = Vec::new();
        // Bytes are counted in the agent wire form (`wire_size`): the envelope of a truncated
        // snapshot, plus each chosen element and its separator.
        let mut spent = encoded_size(&self.snapshot(
            source,
            Vec::new(),
            hints.clone(),
            keyboard_visible,
            distinct.len(),
            &[AgentTruncationCause::ByteBudget],
        ));
        for position in priority {
            if chosen.len() >= self.budget.maximum_elements {
                causes.push(AgentTruncationCause::ElementBudget);
                break;
            }
            let cost = wire_size(&shaped(distinct[position], position)).saturating_add(1);
            if spent.saturating_add(cost) > self.budget.maximum_encoded_bytes {
                causes.push(AgentTruncationCause::ByteBudget);
                break;
            }
            spent += cost;
            let insertion = chosen
                .iter()
                .position(|&c| c > position)
                .unwrap_or(chosen.len());
            chosen.insert(insertion, position);
        }
        let projected: Vec<PerceptionElement> = chosen
            .iter()
            .enumerate()
            .map(|(index, &position)| shaped(distinct[position], index))
            .collect();
        // Every distinct useful element the budget left out.
        let omitted = if causes.is_empty() {
            0
        } else {
            distinct.len() - chosen.len()
        };
        self.snapshot(source, projected, hints, keyboard_visible, omitted, &causes)
    }

    fn snapshot(
        &self,
        source: &PerceptionSnapshot,
        elements: Vec<PerceptionElement>,
        offscreen: Vec<PerceptionOffscreenHint>,
        keyboard_visible: Option<bool>,
        omitted_element_count: usize,
        causes: &[AgentTruncationCause],
    ) -> PerceptionSnapshot {
        let mut reasons = Vec::new();
        if source.truncated {
            let reason = source.truncation_reason.as_deref().unwrap_or("unspecified");
            reasons.push(format!("source:{reason}"));
        }
        reasons.extend(causes.iter().map(|c| c.as_str().to_owned()));
        let truncated = !reasons.is_empty();
        PerceptionSnapshot {
            snapshot_id: source.snapshot_id.clone(),
            projection: PerceptionProjection::Agent,
            device_id: source.device_id.clone(),
            application_id: source.application_id.clone(),
            geometry: source.geometry,
            quality: if truncated {
                PerceptionQuality::Truncated
            } else {
                PerceptionQuality::Complete
            },
            truncated,
            truncation_reason: truncated.then(|| reasons.join(";")),
            omitted_element_count,
            keyboard_visible,
            readiness: source.readiness,
            elements,
            offscreen: (!offscreen.is_empty()).then_some(offscreen),
            presence: source.presence,
            screen_reader: source.screen_reader.clone(),
            session_id: source.session_id.clone(),
            generation: source.generation,
            mutation_sequence: source.mutation_sequence,
            captured_at_monotonic_nanoseconds: source.captured_at_monotonic_nanoseconds,
            semantic_fingerprint: source.semantic_fingerprint.clone(),
        }
    }

    /// Spent first when the budget cannot hold everything: what the agent acts on, and the system
    /// surface that says whose controls follow.
    pub fn is_priority(element: &PerceptionElement) -> bool {
        is_interactive(element.role)
            || (element.role == PerceptionRole::Window && element.system_owner.is_some())
    }

    fn compact(
        &self,
        source: &PerceptionElement,
        index: usize,
        offscreen: Option<PerceptionOffscreenSide>,
        covered_by: Option<String>,
    ) -> PerceptionElement {
        use PerceptionClippedField as Field;
        let mut clipped_fields = Vec::new();
        let limit = self.budget.maximum_text_characters;
        let mut shown = |value: Option<&str>, field| {
            let (text, clipped) = AgentTextClip::clip(value?, limit);
            if clipped {
                clipped_fields.push(field);
            }
            Some(text.into_owned())
        };
        let platform_role = shown(Some(&source.platform_role), Field::PlatformRole)
            .unwrap_or_else(|| source.platform_role.clone());
        let label = shown(source.label.as_deref(), Field::Label);
        let title = shown(source.title.as_deref(), Field::Title);
        let value = shown(source.value.as_deref(), Field::Value);
        let placeholder = shown(source.placeholder.as_deref(), Field::Placeholder);
        // The agent projection spends a byte budget per element: only a positive flag tells the
        // agent something, so an observed `false` is dropped like an absent one.
        let positive = |flag: Option<bool>| (flag == Some(true)).then_some(true);
        // Same budget rule: a scroll container says so, and only then whether it can move.
        let scrolls = source.scrollable == Some(true);
        PerceptionElement {
            element_id: format!("node-{index}"),
            stable_id: source.stable_id.clone(),
            parent_element_id: None,
            index,
            depth: 0,
            role: source.role,
            platform_role,
            // An identifier is a key: cut, it names nothing, so it always goes whole.
            accessibility_identifier: source.accessibility_identifier.clone(),
            label,
            title,
            value,
            placeholder,
            frame_in_screen_points: rounded(&source.frame_in_screen_points),
            enabled: source.enabled,
            focused: source.focused,
            selected: source.selected,
            heading: positive(source.heading),
            checkable: positive(source.checkable),
            checked: source.checked.filter(|_| source.checkable == Some(true)),
            system_owner: source
                .system_owner
                .clone()
                .filter(|_| source.role == PerceptionRole::Window),
            scrollable: positive(source.scrollable),
            can_scroll_forward: source.can_scroll_forward.filter(|_| scrolls),
            can_scroll_backward: source.can_scroll_backward.filter(|_| scrolls),
            activation_point_in_screen_points: None,
            accessibility_hint: None,
            clipped_fields: (!clipped_fields.is_empty()).then_some(clipped_fields),
            offscreen,
            covered_by,
        }
    }

    /// Whether the system keyboard is up. Up = some part of it sits on screen: a dismissed keyboard
    /// a platform keeps in the tree, parked below the viewport, is not up. With no keyboard in the
    /// tree (Android draws it in its own window) the source's word stands.
    pub fn keyboard_visible(snapshot: &PerceptionSnapshot) -> Option<bool> {
        Self::keyboard_visible_with(
            snapshot,
            &Self::system_keyboard_element_ids(&snapshot.elements),
        )
    }

    fn keyboard_visible_with(
        snapshot: &PerceptionSnapshot,
        keyboard: &HashSet<&str>,
    ) -> Option<bool> {
        if keyboard.is_empty() {
            return snapshot.keyboard_visible;
        }
        let viewport = snapshot.geometry.viewport_in_screen_points;
        Some(snapshot.elements.iter().any(|e| {
            keyboard.contains(e.element_id.as_str())
                && Self::placement(&e.frame_in_screen_points, &viewport) == Placement::OnScreen
        }))
    }

    /// Every element of the system keyboard, by identity (`CoverageRule::keyboard_members`, the same
    /// set the tap's `covered` refusal joins into one surface): the platform's `keyboard` role and
    /// its subtree, any stray `key`, and in the keyboard's window the row iOS draws beside it
    /// (globe, dictation): a known control identifier or anything from the keyboard's top down.
    pub fn system_keyboard_element_ids(elements: &[PerceptionElement]) -> HashSet<&str> {
        let members = Self::keyboard_members(elements);
        elements
            .iter()
            .zip(members)
            .filter(|(_, member)| *member)
            .map(|(e, _)| e.element_id.as_str())
            .collect()
    }

    /// `system_keyboard_element_ids` by position in `elements`.
    pub fn keyboard_members(elements: &[PerceptionElement]) -> Vec<bool> {
        let positions = positions_by_id(elements);
        let candidates: Vec<KeyboardCandidate> = elements
            .iter()
            .map(|element| KeyboardCandidate {
                parent: element
                    .parent_element_id
                    .as_deref()
                    .and_then(|id| positions.get(id).copied()),
                is_keyboard: element.role == PerceptionRole::Keyboard,
                is_key: element.role == PerceptionRole::Key,
                is_window: element.role == PerceptionRole::Window,
                is_known_control: Self::is_known_keyboard_control(
                    element.accessibility_identifier.as_deref(),
                ),
                frame: Some(element.frame_in_screen_points),
                is_unnamed: false,
            })
            .collect();
        CoverageRule::keyboard_members(&candidates, None)
    }

    /// A control key iOS draws beside the keyboard, by its system accessibility identifier only.
    /// Public so the canonical tree reads the same keyboard identity. The globe carries no
    /// identifier, only a label in the device's language ("Next keyboard", "Próximo teclado"): it
    /// joins the keyboard by geometry instead.
    pub fn is_known_keyboard_control(identifier: Option<&str>) -> bool {
        identifier.is_some_and(|i| {
            KEYBOARD_CONTROL_IDENTIFIERS.contains(&trimmed(i).to_lowercase().as_str())
        })
    }

    /// On screen = the element's center inside the viewport (half a point of slack for rounding):
    /// where the tap lands. The one rule for "is it on screen?": the agent projection, the canonical
    /// accessibility tree's `standard` detail and the tap's resolver all use it, so an element
    /// listed on screen is one the tap would touch on the screen.
    pub fn placement(frame: &ScreenRect, viewport: &ScreenRect) -> Placement {
        if !(frame.width > 0.0
            && frame.height > 0.0
            && viewport.width > 0.0
            && viewport.height > 0.0)
        {
            return Placement::Unplaceable;
        }
        place(
            frame.x + frame.width / 2.0,
            frame.y + frame.height / 2.0,
            viewport,
        )
    }

    /// Where a touch point falls against the viewport, with the same slack.
    pub fn point_placement(point: ScreenPoint, viewport: &ScreenRect) -> Placement {
        place(point.x, point.y, viewport)
    }

    /// The first non-blank text of the element; `including_identifier` lets a bare identifier count
    /// (an element worth listing), while hints only show what a person reads.
    pub fn best_text(element: &PerceptionElement, including_identifier: bool) -> Option<&str> {
        [
            &element.label,
            &element.title,
            &element.value,
            &element.placeholder,
        ]
        .into_iter()
        .chain(including_identifier.then_some(&element.accessibility_identifier))
        .find_map(|v| v.as_deref().and_then(non_blank))
    }

    /// `stable-<64 hex>` as `stable-<16 hex>`, the canonical identity's prefix.
    pub fn agent_stable_id(stable_id: &str) -> String {
        let Some(digest) = stable_id.strip_prefix("stable-") else {
            return stable_id.to_owned();
        };
        let short: String = digest
            .chars()
            .take(Self::AGENT_STABLE_ID_HEX_DIGITS)
            .collect();
        format!("stable-{short}")
    }
}

fn place(x: f64, y: f64, viewport: &ScreenRect) -> Placement {
    use PerceptionOffscreenSide as Side;
    if !(viewport.width > 0.0 && viewport.height > 0.0) {
        return Placement::Unplaceable;
    }
    let slack = ON_SCREEN_SLACK_POINTS;
    if y > viewport.y + viewport.height + slack {
        Placement::Offscreen(Side::Below)
    } else if y < viewport.y - slack {
        Placement::Offscreen(Side::Above)
    } else if x > viewport.x + viewport.width + slack {
        Placement::Offscreen(Side::Right)
    } else if x < viewport.x - slack {
        Placement::Offscreen(Side::Left)
    } else {
        Placement::OnScreen
    }
}

fn is_useful(element: &PerceptionElement) -> bool {
    if is_interactive(element.role) {
        return true;
    }
    // A scrollable container tells the agent that the screen or pane can scroll, even without an ID
    // or label.
    if element.scrollable == Some(true) {
        return true;
    }
    // A system surface drawn over the app (a permission dialog, SpringBoard's alert) stays, so the
    // agent sees whose elements follow; its controls are ordinary elements to act on.
    if element.role == PerceptionRole::Window && element.system_owner.is_some() {
        return true;
    }
    !matches!(
        element.role,
        PerceptionRole::Application | PerceptionRole::Window
    ) && AgentPerceptionProjector::best_text(element, true).is_some()
}

fn deduplication_key(element: &PerceptionElement) -> String {
    let text = |value: &Option<String>| crate::text::composed(value.as_deref().unwrap_or(""));
    let frame = element.frame_in_screen_points;
    [
        element.role.as_str().to_owned(),
        text(&element.accessibility_identifier),
        text(&element.label.clone().or_else(|| element.title.clone())),
        text(&element.value),
        (frame.x.round() as i64).to_string(),
        (frame.y.round() as i64).to_string(),
        (frame.width.round() as i64).to_string(),
        (frame.height.round() as i64).to_string(),
    ]
    .join("|")
}

/// Frames in tenths of a point: far finer than any touch target, and a third of the bytes of a full
/// double (`100.57142857142857`). Only the agent projection rounds; grounding reads the canonical
/// snapshot.
fn rounded(frame: &ScreenRect) -> ScreenRect {
    let tenth = |value: f64| (value * 10.0).round() / 10.0;
    ScreenRect::new(
        tenth(frame.x),
        tenth(frame.y),
        tenth(frame.width),
        tenth(frame.height),
    )
    .unwrap_or(*frame)
}

/// The encoded length as the budget counts it: JSON that also escapes `/` as `\/`, so every slash
/// costs one byte more. An encoding failure would be a programming error (every field is a plain
/// value); reporting the budget as exceeded keeps the projection bounded either way.
fn encoded_size<T: Serialize>(value: &T) -> usize {
    serde_json::to_vec(value).map_or(usize::MAX, |json| {
        json.len() + json.iter().filter(|&&b| b == b'/').count()
    })
}

/// One element as the agent projection travels: short identity, and no `index`/`depth` (a flat,
/// renumbered list: `elementId` already says the position).
fn wire_size(element: &PerceptionElement) -> usize {
    let full = encoded_size(element);
    if full == usize::MAX {
        return usize::MAX / 4;
    }
    // Each dropped member takes its `"key":value` and one separator with it.
    let index = format!("\"index\":{},", element.index).len();
    let depth = format!("\"depth\":{},", element.depth).len();
    let identity = element.stable_id.len()
        - AgentPerceptionProjector::agent_stable_id(&element.stable_id).len();
    full - index - depth - identity
}

/// Groups useful off-screen content by side, keeping distinct texts in document order.
struct OffscreenCollector {
    maximum_text_characters: usize,
    labels: HashMap<PerceptionOffscreenSide, Vec<String>>,
    unlabeled: HashMap<PerceptionOffscreenSide, usize>,
}

impl OffscreenCollector {
    fn new(maximum_text_characters: usize) -> Self {
        Self {
            maximum_text_characters,
            labels: HashMap::new(),
            unlabeled: HashMap::new(),
        }
    }

    fn add(&mut self, element: &PerceptionElement, side: PerceptionOffscreenSide) {
        // Icon fonts draw from the private-use areas: nothing a person reads.
        let readable = |c: char| {
            !crate::input::is_private_use(c) && !is_blank_scalar(c)
        };
        let Some(text) = AgentPerceptionProjector::best_text(element, false)
            .filter(|t| t.chars().any(readable))
        else {
            // An element with no readable text still counts: something is there to scroll to.
            *self.unlabeled.entry(side).or_default() += 1;
            return;
        };
        let shown = AgentTextClip::clip(text, self.maximum_text_characters)
            .0
            .into_owned();
        let labels = self.labels.entry(side).or_default();
        if !labels.contains(&shown) {
            labels.push(shown);
        }
    }

    fn hints(mut self) -> Vec<PerceptionOffscreenHint> {
        use PerceptionOffscreenSide as Side;
        [Side::Above, Side::Below, Side::Left, Side::Right]
            .into_iter()
            .filter_map(|side| {
                let mut texts = self.labels.remove(&side).unwrap_or_default();
                let count = texts.len() + self.unlabeled.get(&side).copied().unwrap_or(0);
                texts.truncate(AgentPerceptionProjector::MAXIMUM_OFFSCREEN_LABELS);
                (count > 0).then_some(PerceptionOffscreenHint {
                    side,
                    count,
                    labels: texts,
                })
            })
            .collect()
    }
}
