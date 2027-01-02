//! The accessibility elements a read walks, and what one of them answers.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use trail_base::{OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_ios_shared::{IosAccessibilityRawValue, IosAccessibilityRoles, IosAccessibilitySemanticFlags};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenGeometry, ScreenPoint, ScreenRect};
use trail_tools::{AccessibilityNode, AccessibilityNodeInit, accessibility_limits};

use crate::hit_geometry::upright_frame;
use crate::tree_view::IosAccessibilityTreeView;

pub(crate) static TREE_LOG: Logger = Logger::new(Area::Ios, "accessibility.tree");

/// One attribute as the platform handed it over.
#[derive(Debug, Clone)]
pub(crate) enum AxValue<E> {
    Text(String),
    Number { double: f64, unsigned: u64, boolean: bool, text: String },
    Rect { x: f64, y: f64, width: f64, height: f64 },
    Point { x: f64, y: f64 },
    Elements(Vec<E>),
    Other,
}

pub(crate) type Attributes<E> = HashMap<&'static str, AxValue<E>>;

/// All callbacks for one translator token share the same deadline, including callbacks
/// obtained before the optional probes begin.
#[derive(Clone)]
pub(crate) struct RequestBudget {
    clock: SharedClock,
    deadline: Arc<AtomicU64>,
}

impl RequestBudget {
    pub fn new(clock: SharedClock) -> Self {
        Self { clock, deadline: Arc::new(AtomicU64::new(u64::MAX)) }
    }

    pub fn limit(&self, duration: Duration) -> OnDrop<impl FnOnce() + use<>> {
        let deadline = self.deadline.clone();
        let previous = deadline.swap(monotonic_deadline(duration, self.clock.now()), Ordering::Relaxed);
        OnDrop::new(move || deadline.store(previous, Ordering::Relaxed))
    }

    /// Moves a deadline by time that was not the guest's.
    pub fn extend(&self, duration: Duration) {
        let end = self.deadline.load(Ordering::Relaxed);
        if end != u64::MAX {
            self.deadline.store(monotonic_deadline(duration, end), Ordering::Relaxed);
        }
    }

    pub fn remaining(&self, maximum: Duration) -> Duration {
        let end = self.deadline.load(Ordering::Relaxed);
        if end == u64::MAX {
            return maximum;
        }
        maximum.min(Duration::from_nanos(end.saturating_sub(self.clock.now())))
    }
}

/// The platform's accessibility elements as one read with one bridge token sees them.
pub(crate) trait AccessibilityElements {
    type Element: Clone;

    /// Stable for as long as the element is retained.
    fn identity(&self, element: &Self::Element) -> usize;
    /// Ties the element's translation to the read's bridge token.
    fn bind(&mut self, element: &Self::Element) -> TrailResult<()>;
    /// The named attributes the element answers; an attribute it lacks is absent.
    fn attributes(&mut self, element: &Self::Element, names: &[&'static str])
    -> TrailResult<Attributes<Self::Element>>;
    fn attribute_names(&mut self, element: &Self::Element) -> Vec<String>;
    fn process_id(&mut self, element: &Self::Element) -> Option<i32>;
    /// The element at a point of a display, already bound to the token.
    fn element_at(&mut self, point: (f64, f64), display_id: u32) -> TrailResult<Option<Self::Element>>;
    /// The current frontmost translation, independent of the cached root element.
    fn frontmost_process_id(&self) -> TrailResult<Option<i32>>;
    fn request_budget(&self) -> Option<RequestBudget>;
    /// Equality and hash as the platform defines them.
    fn is_equal(&self, left: &Self::Element, right: &Self::Element) -> bool;
    fn hash(&self, element: &Self::Element) -> u64;
    /// Round trips to the guest so far.
    fn request_count(&self) -> usize;
    fn check_cancelled(&self) -> TrailResult<()>;
}

pub(crate) struct CapturedElement<E> {
    pub element: E,
    /// The guest process the element belongs to. The keyboard reports the app's own process;
    /// the status bar, found by hit-test over the app's area, reports SpringBoard's.
    pub process_id: Option<i32>,
    pub role: Option<String>,
    pub subrole: Option<String>,
    pub label: Option<String>,
    pub identifier: Option<String>,
    pub value: Option<String>,
    pub help: Option<String>,
    pub placeholder: Option<String>,
    pub role_description: Option<String>,
    pub frame: Option<ScreenRect>,
    pub activation_point: Option<ScreenPoint>,
    pub enabled: Option<bool>,
    pub focused: Option<bool>,
    pub selected: Option<bool>,
    pub traits_raw: Option<u64>,
    pub secure: bool,
    pub flags: IosAccessibilitySemanticFlags,
    pub children: Vec<E>,
}

impl<E> CapturedElement<E> {
    pub fn node(&self, index: usize, parent_index: Option<usize>, depth: usize) -> TrailResult<AccessibilityNode> {
        AccessibilityNode::new(AccessibilityNodeInit {
            index,
            parent_index,
            depth,
            role: self.role.clone(),
            subrole: self.subrole.clone(),
            label: self.label.clone(),
            identifier: self.identifier.clone(),
            value: self.value.clone(),
            help: self.help.clone(),
            placeholder: self.placeholder.clone(),
            role_description: self.role_description.clone(),
            frame_in_screen_points: self.frame,
            activation_point_in_screen_points: self.activation_point,
            enabled: self.enabled,
            focused: self.focused,
            selected: self.selected,
            traits_raw: self.traits_raw,
            secure: self.secure,
            heading: self.flags.heading,
            checkable: self.flags.checkable,
            checked: self.flags.checked,
            application_id: None,
            native_role: None,
        })
    }
}

/// Round trips spent per step of capturing elements in one read (debug log only).
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct CaptureRequests {
    pub captures: usize,
    pub bind: usize,
    pub batch: usize,
    pub value: usize,
}

/// A role description, its role and subrole, to the description the app itself set.
pub(crate) type AppRoleDescription = fn(Option<&str>, Option<&str>, Option<&str>) -> Option<String>;

/// The elements of one read and what each answered, so an element is asked once.
pub(crate) struct Captures<E> {
    geometry: ScreenGeometry,
    pub view: IosAccessibilityTreeView,
    pub elements: HashMap<usize, CapturedElement<E>>,
    pub requests: CaptureRequests,
    /// The description, unless the host made it up (`appOwn`); see [`crate::native`].
    pub app_role_description: AppRoleDescription,
    /// Whether to log the navigation orders a container answers.
    pub navigation_probe: bool,
}

impl<E: Clone> Captures<E> {
    pub fn new(
        view: IosAccessibilityTreeView,
        geometry: ScreenGeometry,
        app_role_description: AppRoleDescription,
    ) -> Self {
        Self {
            geometry,
            view,
            elements: HashMap::new(),
            requests: CaptureRequests::default(),
            app_role_description,
            navigation_probe: false,
        }
    }

    /// Reads `element` once; returns its identity, the key into [`Self::elements`].
    pub fn capture<S: AccessibilityElements<Element = E>>(
        &mut self,
        source: &mut S,
        element: &E,
    ) -> TrailResult<usize> {
        let identity = source.identity(element);
        if self.elements.contains_key(&identity) {
            return Ok(identity);
        }
        let at_start = source.request_count();
        source.bind(element)?;
        let after_bind = source.request_count();

        // `AXActivationPoint` is asked for by name on purpose: it is NOT in the element's
        // `accessibilityAttributeNames` (22 names listed, it is not among them), yet
        // `accessibilityMultipleAttributes:` returns it. Trusting the list would have dropped it
        // silently. `AXRoleDescription` triggers an extra guest round trip per node and is only
        // surfaced by the assistive accessibility tree, never by Perception.
        let mut names = vec![
            "AXRole",
            "AXSubrole",
            "AXDescription",
            "AXIdentifier",
            "AXFrame",
            "AXActivationPoint",
            "AXEnabled",
            "AXFocused",
            "AXSelected",
            "AXHelp",
            "AXPlaceholderValue",
            "AXTraits",
            "AXChildren",
        ];
        if self.view == IosAccessibilityTreeView::Assistive {
            names.push("AXRoleDescription");
        }
        let mut attributes = source.attributes(element, &names)?;
        let after_batch = source.request_count();
        let role = text(&attributes, "AXRole");
        let subrole = text(&attributes, "AXSubrole");
        let label = text(&attributes, "AXDescription");
        let identifier = text(&attributes, "AXIdentifier");
        let traits_raw = traits(&attributes);
        let secure = role.as_deref() == Some("AXSecureTextField")
            || subrole.as_deref() == Some("AXSecureTextField")
            || traits_raw.is_some_and(|traits| traits & accessibility_limits::SECURE_TEXT_FIELD_TRAIT_BIT != 0);

        let raw_value =
            if should_read_value(role.as_deref(), label.as_deref(), identifier.as_deref(), traits_raw, secure) {
                source.attributes(element, &["AXValue"])?.remove("AXValue")
            } else {
                None
            };
        let value = match &raw_value {
            Some(AxValue::Text(text)) => Some(text.clone()),
            Some(AxValue::Number { text, .. }) => Some(text.clone()),
            _ => None,
        };
        let after_value = source.request_count();
        self.requests.bind += after_bind - at_start;
        self.requests.batch += after_batch - after_bind;
        self.requests.value += after_value - after_batch;
        self.requests.captures += 1;
        let flags = IosAccessibilitySemanticFlags::read(
            role.as_deref(),
            subrole.as_deref(),
            traits_raw,
            match &raw_value {
                Some(AxValue::Text(text)) => Some(IosAccessibilityRawValue::Text(text)),
                Some(AxValue::Number { double, .. }) => Some(IosAccessibilityRawValue::Number(*double)),
                _ => None,
            },
        );

        let help = text(&attributes, "AXHelp");
        let placeholder = text(&attributes, "AXPlaceholderValue");
        let role_description = (self.app_role_description)(
            text(&attributes, "AXRoleDescription").as_deref(),
            role.as_deref(),
            subrole.as_deref(),
        );
        let frame = raw_frame(&attributes).map(|frame| upright_frame(role.as_deref(), frame, &self.geometry));
        let activation_point = match attributes.get("AXActivationPoint") {
            Some(&AxValue::Point { x, y }) => ScreenPoint::new(x, y).ok(),
            _ => None,
        };
        let boolean = |name: &str| match attributes.get(name) {
            Some(AxValue::Number { boolean, .. }) => Some(*boolean),
            _ => None,
        };
        let (enabled, focused, selected) = (boolean("AXEnabled"), boolean("AXFocused"), boolean("AXSelected"));
        let children = match attributes.remove("AXChildren") {
            Some(AxValue::Elements(children)) => children,
            _ => Vec::new(),
        };
        if self.navigation_probe && children.len() > 1 {
            probe_navigation_order(source, element, role.as_deref(), &children)?;
        }
        let captured = CapturedElement {
            element: element.clone(),
            process_id: source.process_id(element),
            role,
            subrole,
            label,
            identifier,
            value,
            help,
            placeholder,
            role_description,
            frame,
            activation_point,
            enabled,
            focused,
            selected,
            traits_raw,
            secure,
            flags,
            children,
        };
        self.elements.insert(identity, captured);
        Ok(identity)
    }

    /// [`Self::capture`] and the answer.
    pub fn captured<S: AccessibilityElements<Element = E>>(
        &mut self,
        source: &mut S,
        element: &E,
    ) -> TrailResult<&CapturedElement<E>> {
        let identity = self.capture(source, element)?;
        self.at(identity)
    }

    pub fn at(&self, identity: usize) -> TrailResult<&CapturedElement<E>> {
        self.elements
            .get(&identity)
            .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "An accessibility element was not captured."))
    }
}

fn traits<E>(attributes: &Attributes<E>) -> Option<u64> {
    match attributes.get("AXTraits") {
        Some(AxValue::Number { unsigned, .. }) => Some(*unsigned),
        _ => None,
    }
}

fn raw_frame<E>(attributes: &Attributes<E>) -> Option<ScreenRect> {
    match attributes.get("AXFrame") {
        Some(&AxValue::Rect { x, y, width, height }) => ScreenRect::new(x, y, width, height).ok(),
        _ => None,
    }
}

/// A hit-test already bound the element. Keep foreign content out of the app's capture cache
/// and never request a label, value or children for this diagnostic.
pub(crate) fn button_frame<S: AccessibilityElements>(
    source: &mut S,
    element: &S::Element,
) -> TrailResult<Option<ScreenRect>> {
    let attributes = source.attributes(element, &["AXRole", "AXSubrole", "AXTraits", "AXFrame"])?;
    let role = IosAccessibilityRoles::canonical(
        text(&attributes, "AXRole").as_deref(),
        text(&attributes, "AXSubrole").as_deref(),
        traits(&attributes),
    );
    Ok(if role == trail_runtime::PerceptionRole::Button { raw_frame(&attributes) } else { None })
}

fn text<E>(attributes: &Attributes<E>, name: &str) -> Option<String> {
    match attributes.get(name) {
        Some(AxValue::Text(text)) => Some(text.clone()),
        _ => None,
    }
}

pub(crate) fn should_read_value(
    role: Option<&str>,
    label: Option<&str>,
    identifier: Option<&str>,
    traits_raw: Option<u64>,
    secure: bool,
) -> bool {
    let Some(role) = role.filter(|role| !secure && proven_safe_to_read_value(role)) else { return false };
    const ADJUSTABLE_TRAIT_BIT: u64 = 1 << 12;
    let value_traits = ADJUSTABLE_TRAIT_BIT
        | accessibility_limits::TOGGLE_BUTTON_TRAIT_BIT
        | IosAccessibilityRoles::UPDATES_FREQUENTLY_TRAIT_BIT;
    if traits_raw.is_some_and(|traits| traits & value_traits != 0) {
        return true;
    }
    let filled = |text: Option<&str>| text.is_some_and(|text| !text.is_empty());
    match role {
        "AXApplication" | "AXWindow" | "AXScrollArea" | "AXToolbar" | "AXTabGroup" | "AXList" | "AXTable"
        | "AXOutline" | "AXCollection" | "AXWebArea" | "AXKeyboard" | "AXKey" | "AXImage" | "AXHeading" => false,
        "AXGroup" => filled(label) || filled(identifier),
        "AXStaticText" => !filled(label),
        _ => true,
    }
}

fn proven_safe_to_read_value(role: &str) -> bool {
    if role.is_empty() || role == "AXUnknown" {
        return false;
    }
    if ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(&role) {
        return true;
    }
    let lowered = role.to_lowercase();
    !["textfield", "textarea", "textinput", "searchfield", "combobox", "password", "secure"]
        .iter()
        .any(|marker| lowered.contains(marker))
}

/// Probe (`TRAIL_AX_NAVIGATION_PROBE=1` in the daemon's environment): does the translator
/// expose a navigation order of its own, apart from `AXChildren`? Logs, per container with two
/// or more children, the names it lists and how the candidate order attributes compare.
fn probe_navigation_order<S: AccessibilityElements>(
    source: &mut S,
    element: &S::Element,
    role: Option<&str>,
    children: &[S::Element],
) -> TrailResult<()> {
    const CANDIDATES: [&str; 5] = [
        "AXChildrenInNavigationOrder",
        "AXVisibleChildren",
        "AXElementsInNavigationOrder",
        "AXLinkedUIElements",
        "AXContents",
    ];
    let names = source.attribute_names(element);
    let values = source.attributes(element, &CANDIDATES)?;
    let mut report = Vec::new();
    for name in CANDIDATES {
        let Some(AxValue::Elements(ordered)) = values.get(name) else {
            report.push(format!("{name}=absent"));
            continue;
        };
        let same = ordered.len() == children.len()
            && ordered.iter().zip(children).all(|(left, right)| source.is_equal(left, right));
        let hashes =
            |list: &[S::Element]| list.iter().map(|item| source.hash(item)).collect::<std::collections::HashSet<_>>();
        let same_set = hashes(ordered) == hashes(children);
        report.push(format!("{name}={} same={same} sameSet={same_set}", ordered.len()));
    }
    TREE_LOG.debug(
        "AX nav probe",
        &[
            ("role", LogValue::private(role.unwrap_or("?"))),
            ("children", LogValue::public(children.len())),
            ("report", LogValue::private(report.join(" "))),
            ("names", LogValue::private(names.join(","))),
        ],
    );
    Ok(())
}
