//! Builds the canonical accessibility tree from a provider's flat pre-order capture.
//!
//! The only place that decides role, traits, reading order, collapse and the application filter,
//! so the daemon API, the CLI, MCP and the Desktop read the same tree. Definitions per platform
//! live in the Trail docs.

use std::collections::{HashMap, HashSet};

use trail_runtime::{
    AgentPerceptionProjector, CoverageItem, CoverageRule, CoverageStructure, DeviceNamespace,
    DevicePlatform, KeyboardCandidate, PerceptionOffscreenSide, Placement, ScreenRect,
};

use super::{
    AccessibilityElementRole, AccessibilityNode, AccessibilityNormalizedFrame,
    AccessibilityScreenSize, AccessibilityTreeDetail, AccessibilityTreeDocument,
    AccessibilityTreeElement, AccessibilityTreeFilterSummary, AccessibilityTreeLayer,
    AccessibilityTreeOptions, AccessibilityTreePayload, IosAccessibilityTraitTable,
};

/// The processes that draw the system's chrome over an app: the status bar.
const SYSTEM_CHROME_OWNERS: [&str; 2] = ["com.apple.springboard", "com.android.systemui"];

/// Role the Android runner gives the container of the `TYPE_INPUT_METHOD` window. No view class
/// derives it (the colon), so an app's own `Keyboard` view stays content.
const ANDROID_KEYBOARD_ROLE: &str = "trail:Keyboard";

/// Default descriptions the platform gives under a name other than the canonical role (measured on
/// iOS 26.2: a search field says "search text field").
const PLATFORM_DEFAULT_ROLE_DESCRIPTIONS: [&str; 11] = [
    "searchtextfield",
    "securetextfield",
    "textfield",
    "statictext",
    "group",
    "scrollarea",
    "radiobutton",
    "checkbox",
    "popupbutton",
    "progressindicator",
    "webarea",
];

pub struct AccessibilityTreeBuilder;

struct Walk<'a> {
    payload: &'a AccessibilityTreePayload,
    options: &'a AccessibilityTreeOptions,
    viewport: ScreenRect,
    platform: DevicePlatform,
    include_all: bool,
    keeps_offscreen: bool,
    position_by_index: HashMap<usize, usize>,
    children_by_parent: HashMap<usize, Vec<usize>>,
    roles: Vec<AccessibilityElementRole>,
    traits: Vec<Vec<String>>,
    hidden: HashSet<usize>,
    reading_order: HashMap<usize, usize>,
    covered_by: HashMap<usize, String>,
    collapsed: usize,
    excluded: usize,
    emitted: usize,
}

impl Walk<'_> {
    fn owner<'n>(&'n self, node: &'n AccessibilityNode) -> Option<&'n str> {
        node.application_id
            .as_deref()
            .or(self.payload.application_id.as_deref())
    }

    fn is_excluded(&self, node: &AccessibilityNode) -> bool {
        match self.options.application_id.as_deref() {
            Some(filter) => self.owner(node) != Some(filter),
            None => false,
        }
    }

    fn emit(&mut self, index: usize) -> Vec<AccessibilityTreeElement> {
        let Some(&position) = self.position_by_index.get(&index) else {
            return Vec::new();
        };
        if self.hidden.contains(&index) {
            return Vec::new();
        }
        let payload = self.payload;
        let node = &payload.nodes[position];
        let child_indices = self.children_by_parent.get(&index).cloned();
        let children: Vec<AccessibilityTreeElement> = child_indices
            .unwrap_or_default()
            .into_iter()
            .flat_map(|child| self.emit(child))
            .collect();
        if self.is_excluded(node) {
            self.excluded += 1;
            return children;
        }
        let role = self.roles[position];
        if !self.include_all
            && AccessibilityTreeBuilder::is_empty_wrapper(
                node,
                role,
                self.reading_order.contains_key(&index),
                self.platform,
            )
        {
            self.collapsed += 1;
            return children;
        }
        self.emitted += 1;
        let node_owner = self.owner(node);
        let application_id = if node_owner == payload.application_id.as_deref() {
            None
        } else {
            node_owner.map(str::to_owned)
        };
        let traits = self.traits[position].clone();
        let role_description = if self.include_all {
            non_empty(node.role_description.as_deref())
        } else {
            AccessibilityTreeBuilder::informative_role_description(
                node.role_description.as_deref(),
                role,
                &traits,
            )
        };
        vec![AccessibilityTreeElement {
            id: format!("e{}", node.index),
            role,
            label: non_empty(node.label.as_deref()),
            value: non_empty(node.value.as_deref()),
            hint: non_empty(node.help.as_deref()),
            placeholder: non_empty(node.placeholder.as_deref()),
            role_description,
            identifier: non_empty(node.identifier.as_deref()),
            frame: node
                .frame_in_screen_points
                .and_then(|frame| AccessibilityTreeBuilder::normalized(&frame, &self.viewport)),
            traits,
            reading_order: self.reading_order.get(&index).copied(),
            application_id,
            native_role: if self.include_all {
                AccessibilityTreeBuilder::native_role(node, self.platform)
            } else {
                None
            },
            covered_by: self.covered_by.get(&node.index).cloned(),
            offscreen: if self.keeps_offscreen {
                AccessibilityTreeBuilder::offscreen_side(node, &self.viewport)
            } else {
                None
            },
            children,
        }]
    }
}

impl AccessibilityTreeBuilder {
    pub fn document(
        payload: &AccessibilityTreePayload,
        namespace: DeviceNamespace,
        options: &AccessibilityTreeOptions,
    ) -> AccessibilityTreeDocument {
        let platform = namespace.platform();
        let nodes = &payload.nodes;
        let viewport = payload.geometry.viewport_in_screen_points;
        let include_all = options.detail == AccessibilityTreeDetail::Full;

        let mut children_by_parent: HashMap<usize, Vec<usize>> = HashMap::new();
        let mut roots = Vec::new();
        let mut position_by_index = HashMap::new();
        for (position, node) in nodes.iter().enumerate() {
            position_by_index.entry(node.index).or_insert(position);
        }
        for node in nodes {
            match node.parent_index {
                Some(parent) if position_by_index.contains_key(&parent) => {
                    children_by_parent
                        .entry(parent)
                        .or_default()
                        .push(node.index);
                }
                _ => roots.push(node.index),
            }
        }

        let mut walk = Walk {
            payload,
            options,
            viewport,
            platform,
            include_all,
            keeps_offscreen: options.layers.contains(&AccessibilityTreeLayer::Offscreen),
            position_by_index,
            children_by_parent,
            roles: nodes.iter().map(|node| Self::role(node, platform)).collect(),
            traits: nodes
                .iter()
                .map(|node| Self::trait_names(node, include_all))
                .collect(),
            hidden: HashSet::new(),
            reading_order: HashMap::new(),
            covered_by: HashMap::new(),
            collapsed: 0,
            excluded: 0,
            emitted: 0,
        };

        // The lean default shows what is on screen (the rule shared with the agent projection: the
        // element's center inside the viewport, half a point of slack). A branch whose elements
        // are all off screen leaves; a container off screen stays while something under it is on
        // screen. iOS vends scrolled-away list content (Android does not), so this keeps both
        // platforms alike. The `offscreen` layer keeps them and says which side each lies past.
        let mut offscreen_branch: HashSet<usize> = HashSet::new();
        if !walk.keeps_offscreen {
            for node in nodes.iter().rev() {
                let Some(frame) = node.frame_in_screen_points else {
                    continue;
                };
                let offscreen = matches!(
                    AgentPerceptionProjector::placement(&frame, &viewport),
                    Placement::Offscreen(_)
                );
                if offscreen
                    && walk
                        .children_by_parent
                        .get(&node.index)
                        .is_none_or(|children| {
                            children.iter().all(|child| offscreen_branch.contains(child))
                        })
                {
                    offscreen_branch.insert(node.index);
                }
            }
        }
        let offscreen_count = nodes
            .iter()
            .filter(|node| offscreen_branch.contains(&node.index) && !walk.is_excluded(node))
            .count();

        // A control drawn under another control at the point that would activate it (a button
        // under the tab bar or a navigation bar, a field under the keyboard) stays, and says what
        // covers it: a tap there lands on the cover. Same rule as the tap's `covered` refusal
        // (`CoverageRule`). Only controls: text under its own card's touch surface is not
        // "covered". The keyboard surface covers as one piece: a field under it names the
        // keyboard, never the key or suggestion that happens to sit on its point.
        let controls: Vec<bool> = (0..nodes.len())
            .map(|position| {
                is_interactive(walk.roles[position])
                    && !walk.traits[position].iter().any(|name| name == "disabled")
            })
            .collect();
        let candidates: Vec<KeyboardCandidate> = nodes
            .iter()
            .enumerate()
            .map(|(position, node)| {
                let mut candidate = KeyboardCandidate::default();
                candidate.parent = node
                    .parent_index
                    .and_then(|parent| walk.position_by_index.get(&parent).copied());
                candidate.is_keyboard = walk.roles[position] == AccessibilityElementRole::Keyboard;
                candidate.is_key = walk.roles[position] == AccessibilityElementRole::Key;
                candidate.is_window = walk.roles[position] == AccessibilityElementRole::Window;
                candidate.is_known_control = AgentPerceptionProjector::is_known_keyboard_control(
                    node.identifier.as_deref(),
                );
                candidate.frame = node.frame_in_screen_points;
                candidate.is_unnamed = [&node.label, &node.value, &node.identifier]
                    .iter()
                    .all(|text| is_blank(text.as_deref()));
                candidate
            })
            .collect();
        let keyboard = CoverageRule::keyboard_members(&candidates, payload.keyboard_frame.as_ref());
        let items: Vec<CoverageItem> = nodes
            .iter()
            .enumerate()
            .map(|(position, node)| {
                CoverageItem::new(
                    node.frame_in_screen_points,
                    node.activation_point_in_screen_points,
                    node.depth,
                    controls[position],
                )
            })
            .collect();
        let tab_parent: Vec<Option<usize>> = nodes
            .iter()
            .enumerate()
            .map(|(position, node)| {
                if walk.roles[position] == AccessibilityElementRole::Tab {
                    node.parent_index
                } else {
                    None
                }
            })
            .collect();
        let parents: Vec<Option<usize>> = nodes.iter().map(|node| node.parent_index).collect();
        let coverage_items = CoverageRule::joining_keyboard(
            CoverageRule::marking_bars(
                CoverageRule::joining_tab_bars(items, &tab_parent, &parents),
                &viewport,
            ),
            &keyboard,
        );
        let mut cover_positions: Vec<(usize, usize)> = Vec::new();
        let structure = CoverageStructure::new(&coverage_items);
        for (position, node) in nodes.iter().enumerate() {
            if controls[position]
                && let Some(cover) =
                    CoverageRule::covering_index(position, &coverage_items, &structure, None)
            {
                cover_positions.push((node.index, cover));
            }
        }

        // The keyboard and the system's chrome over the app leave with their subtrees unless their
        // layer is asked for; they still cover what lies under them (`coveredBy` may name one).
        let mut keyboard_hidden: HashSet<usize> = HashSet::new();
        if !options.layers.contains(&AccessibilityTreeLayer::Keyboard) {
            for (position, node) in nodes.iter().enumerate() {
                if keyboard[position] {
                    keyboard_hidden.insert(node.index);
                }
            }
        }
        // Only chrome with nothing to act on: a system surface with an enabled control over the
        // app (Android's screen-capture consent, a heads-up notification) is something the user
        // must answer, so it stays.
        let mut system_hidden: HashSet<usize> = HashSet::new();
        if !options.layers.contains(&AccessibilityTreeLayer::System) {
            let mut chrome_root: HashMap<usize, usize> = HashMap::new();
            let mut roots_with_controls: HashSet<usize> = HashSet::new();
            for (position, node) in nodes.iter().enumerate() {
                let parent_root = node
                    .parent_index
                    .and_then(|parent| chrome_root.get(&parent).copied());
                let node_owner = walk.owner(node);
                let is_chrome = node_owner != payload.application_id.as_deref()
                    && node_owner.is_some_and(|owner| SYSTEM_CHROME_OWNERS.contains(&owner));
                let Some(root) = parent_root.or(is_chrome.then_some(node.index)) else {
                    continue;
                };
                chrome_root.insert(node.index, root);
                if controls[position] {
                    roots_with_controls.insert(root);
                }
            }
            for (index, root) in &chrome_root {
                if !roots_with_controls.contains(root) {
                    system_hidden.insert(*index);
                }
            }
        }
        let keyboard_count = nodes
            .iter()
            .filter(|node| {
                keyboard_hidden.contains(&node.index)
                    && !offscreen_branch.contains(&node.index)
                    && !walk.is_excluded(node)
            })
            .count();
        let system_count = nodes
            .iter()
            .filter(|node| {
                system_hidden.contains(&node.index)
                    && !keyboard_hidden.contains(&node.index)
                    && !offscreen_branch.contains(&node.index)
                    && !walk.is_excluded(node)
            })
            .count();
        walk.hidden = offscreen_branch
            .iter()
            .chain(&keyboard_hidden)
            .chain(&system_hidden)
            .copied()
            .collect();

        // A bar the lean tree collapses (an unnamed group around a title bar's controls) is named
        // by the first of its own elements the document keeps.
        let shown_position = |position: usize| -> usize {
            if include_all || !coverage_items[position].bar {
                return position;
            }
            let shown = |candidate: usize| {
                let node = &nodes[candidate];
                let role = walk.roles[candidate];
                !walk.is_excluded(node)
                    && !Self::is_empty_wrapper(
                        node,
                        role,
                        Self::is_reading_stop(node, role, platform),
                        platform,
                    )
            };
            if shown(position) {
                return position;
            }
            let mut next = position + 1;
            while next < nodes.len() && nodes[next].depth > nodes[position].depth {
                if shown(next) {
                    return next;
                }
                next += 1;
            }
            position
        };
        // A cover the document leaves out is named by its layer, not by an id the reader cannot
        // find.
        let mut covered_by = HashMap::new();
        for (index, cover_position) in cover_positions {
            let position = shown_position(cover_position);
            let cover = nodes[position].index;
            let name = if keyboard[position] && keyboard_hidden.contains(&cover) {
                "keyboard".to_owned()
            } else if !keyboard[position] && system_hidden.contains(&cover) {
                "system".to_owned()
            } else if offscreen_branch.contains(&cover) {
                "offscreen".to_owned()
            } else {
                format!("e{cover}")
            };
            covered_by.insert(index, name);
        }
        walk.covered_by = covered_by;

        // Reading order is the screen reader's linear order over what the document returns: source
        // pre-order, stops only, after the filters. Collapse never removes a stop.
        let mut reading_order = HashMap::new();
        let mut next_stop = 1;
        for (position, node) in nodes.iter().enumerate() {
            if !walk.is_excluded(node)
                && !walk.hidden.contains(&node.index)
                && Self::is_reading_stop(node, walk.roles[position], platform)
            {
                reading_order.insert(node.index, next_stop);
                next_stop += 1;
            }
        }
        walk.reading_order = reading_order;

        let elements: Vec<AccessibilityTreeElement> =
            roots.into_iter().flat_map(|root| walk.emit(root)).collect();
        AccessibilityTreeDocument {
            schema_version: AccessibilityTreeDocument::CURRENT_SCHEMA_VERSION,
            platform: platform.as_str().to_owned(),
            application_id: payload.application_id.clone(),
            detail: options.detail,
            screen: AccessibilityScreenSize {
                width: viewport.width,
                height: viewport.height,
            },
            observed_traits: Self::observed_traits(nodes, include_all),
            element_count: walk.emitted,
            collapsed_elements: positive(walk.collapsed),
            offscreen_elements: positive(offscreen_count),
            keyboard_elements: positive(keyboard_count),
            system_elements: positive(system_count),
            layers: (!options.layers.is_empty()).then(|| {
                AccessibilityTreeLayer::ALL
                    .into_iter()
                    .filter(|layer| options.layers.contains(layer))
                    .collect()
            }),
            filter: options
                .application_id
                .as_ref()
                .map(|application_id| AccessibilityTreeFilterSummary {
                    application_id: application_id.clone(),
                    excluded_elements: walk.excluded,
                }),
            truncation: payload.truncation_reason.clone(),
            geometry: include_all.then(|| payload.geometry.clone()),
            elements,
        }
    }

    /// `left`, `right`, `above` or `below`, when the element's center lies past the viewport.
    pub fn offscreen_side(node: &AccessibilityNode, viewport: &ScreenRect) -> Option<String> {
        let frame = node.frame_in_screen_points?;
        let Placement::Offscreen(side) = AgentPerceptionProjector::placement(&frame, viewport)
        else {
            return None;
        };
        Some(
            match side {
                PerceptionOffscreenSide::Above => "above",
                PerceptionOffscreenSide::Below => "below",
                PerceptionOffscreenSide::Left => "left",
                PerceptionOffscreenSide::Right => "right",
            }
            .to_owned(),
        )
    }

    /// True traits of one node: the shared booleans first, then the iOS mask, without repeats.
    pub fn trait_names(node: &AccessibilityNode, include_all: bool) -> Vec<String> {
        let mut names: Vec<String> = Vec::new();
        let mut add = |name: &str| {
            if !names.iter().any(|known| known == name) {
                names.push(name.to_owned());
            }
        };
        if node.heading == Some(true) {
            add("heading");
        }
        if node.checkable == Some(true) {
            add("checkable");
        }
        if node.checked == Some(true) {
            add("checked");
        }
        if node.selected == Some(true) {
            add("selected");
        }
        if node.enabled == Some(false) {
            add("disabled");
        }
        if node.focused == Some(true) {
            add("focused");
        }
        if node.secure {
            add("secure");
        }
        if let Some(mask) = node.traits_raw {
            for name in IosAccessibilityTraitTable::names(mask, include_all) {
                add(&name);
            }
        }
        names
    }

    /// A trait is observed when at least one node of the capture reports it, true or false. The
    /// iOS mask is complete wherever it arrives, so every named bit is observed with it.
    pub fn observed_traits(nodes: &[AccessibilityNode], include_all: bool) -> Vec<String> {
        let mut observed: Vec<String> = Vec::new();
        let mut add = |name: &str| {
            if !observed.iter().any(|known| known == name) {
                observed.push(name.to_owned());
            }
        };
        if nodes.iter().any(|node| node.heading.is_some()) {
            add("heading");
        }
        if nodes.iter().any(|node| node.checkable.is_some()) {
            add("checkable");
            add("checked");
        }
        if nodes.iter().any(|node| node.selected.is_some()) {
            add("selected");
        }
        if nodes.iter().any(|node| node.enabled.is_some()) {
            add("disabled");
        }
        if nodes.iter().any(|node| node.focused.is_some()) {
            add("focused");
        }
        add("secure");
        if nodes.iter().any(|node| node.traits_raw.is_some()) {
            for known in IosAccessibilityTraitTable::BITS {
                if known.is_signal || include_all {
                    add(known.name);
                }
            }
        }
        observed
    }

    pub fn role(node: &AccessibilityNode, platform: DevicePlatform) -> AccessibilityElementRole {
        match platform {
            DevicePlatform::Ios => Self::ios_role(node),
            // The runner names the input method window's container by the window, not the view
            // class.
            DevicePlatform::Android => {
                if node.role.as_deref() == Some(ANDROID_KEYBOARD_ROLE) {
                    AccessibilityElementRole::Keyboard
                } else {
                    Self::android_role(node.native_role.as_deref().or(node.role.as_deref()))
                }
            }
        }
    }

    fn ios_role(node: &AccessibilityNode) -> AccessibilityElementRole {
        use AccessibilityElementRole as Role;
        let role = node.role.as_deref().unwrap_or("");
        let subrole = node.subrole.as_deref().unwrap_or("");
        let toggles = ["AXSwitch", "AXToggle"];
        if toggles.contains(&subrole) || toggles.contains(&role) {
            return Role::Switch;
        }
        let declared = match role {
            "AXApplication" => Role::Application,
            "AXWindow" => Role::Window,
            "AXButton" if subrole == "AXTabButton" => Role::Tab,
            "AXButton" => Role::Button,
            "AXPopUpButton" | "AXMenuButton" | "AXPicker" | "AXPickerWheel" => Role::Picker,
            "AXLink" => Role::Link,
            "AXStaticText" | "AXHeading" => Role::Text,
            "AXSearchField" => Role::SearchField,
            "AXTextField" | "AXSecureTextField" | "AXTextArea" | "AXComboBox" => {
                if subrole == "AXSearchField" {
                    Role::SearchField
                } else {
                    Role::TextField
                }
            }
            "AXImage" => Role::Image,
            "AXCheckBox" => Role::Checkbox,
            "AXRadioButton" if subrole == "AXTabButton" => Role::Tab,
            "AXRadioButton" => Role::RadioButton,
            "AXSlider" | "AXIncrementor" | "AXAdjustable" => Role::Slider,
            "AXProgressIndicator" | "AXBusyIndicator" => Role::ProgressIndicator,
            "AXTable" | "AXList" | "AXOutline" | "AXGrid" | "AXCollection" => Role::List,
            "AXCell" | "AXRow" => Role::Cell,
            "AXTabGroup" | "AXTabBar" => Role::TabBar,
            "AXScrollArea" => Role::ScrollView,
            "AXWebArea" => Role::WebView,
            "AXKeyboard" => Role::Keyboard,
            "AXKey" => Role::Key,
            "" | "AXGroup" | "AXLayoutArea" | "AXSplitGroup" | "AXUnknown" => Role::Group,
            _ => Role::Other,
        };
        let Some(mask) = node.traits_raw else {
            return declared;
        };
        let names = IosAccessibilityTraitTable::names(mask, false);
        let has = |name: &str| names.iter().any(|known| known == name);
        // Keyboard keys come as AXButton with the keyboardKey trait (iOS 26.2, measured).
        if has("keyboardKey") && matches!(declared, Role::Button | Role::Group | Role::Other) {
            return Role::Key;
        }
        if !matches!(declared, Role::Group | Role::Other) {
            return declared;
        }
        // A UIKit element without an AX role of its own says what it is through its traits.
        if has("button") {
            Role::Button
        } else if has("link") {
            Role::Link
        } else if has("searchField") {
            Role::SearchField
        } else if has("adjustable") {
            Role::Slider
        } else if has("image") {
            Role::Image
        } else if has("tabBar") {
            Role::TabBar
        } else if has("staticText") || has("heading") {
            Role::Text
        } else {
            declared
        }
    }

    /// Android role from the class name, or from the Runner's short role when no class came.
    pub fn android_role(name: Option<&str>) -> AccessibilityElementRole {
        use AccessibilityElementRole as Role;
        let Some(name) = name.filter(|name| !name.is_empty()) else {
            return Role::Other;
        };
        let short = name
            .split('.')
            .rfind(|part| !part.is_empty())
            .unwrap_or(name)
            .to_lowercase();
        let has = |part: &str| short.contains(part);
        if has("radiobutton") {
            Role::RadioButton
        } else if has("checkbox") {
            Role::Checkbox
        } else if has("switch") || has("togglebutton") {
            Role::Switch
        } else if has("button") {
            Role::Button
        } else if has("edittext") || has("textinput") || has("textfield") {
            Role::TextField
        } else if has("textview") || short == "text" || short == "statictext" {
            Role::Text
        } else if has("image") {
            Role::Image
        } else if has("seekbar") || has("slider") || has("ratingbar") {
            Role::Slider
        } else if has("progressbar") {
            Role::ProgressIndicator
        } else if has("spinner") || has("picker") {
            Role::Picker
        } else if has("webview") {
            Role::WebView
        } else if has("tablayout") || has("tabwidget") {
            Role::TabBar
        } else if has("recyclerview") || has("listview") || has("gridview") {
            Role::List
        } else if has("scrollview") || has("viewpager") {
            Role::ScrollView
        } else if has("layout") || has("viewgroup") || short == "view" {
            Role::Group
        } else {
            Role::Other
        }
    }

    pub fn native_role(node: &AccessibilityNode, platform: DevicePlatform) -> Option<String> {
        match platform {
            DevicePlatform::Ios => {
                let parts: Vec<String> = [&node.role, &node.subrole]
                    .into_iter()
                    .filter_map(|part| non_empty(part.as_deref()))
                    .collect();
                (!parts.is_empty()).then(|| parts.join("/"))
            }
            DevicePlatform::Android => non_empty(node.native_role.as_deref())
                .or_else(|| non_empty(node.role.as_deref())),
        }
    }

    /// Whether the screen reader stops at this node.
    ///
    /// Android: the Runner already projects TalkBack's focus tree (vendored focus rules), so every
    /// node is a stop. iOS: AXPTranslator vends containers too; VoiceOver stops at an element with
    /// something to say or an interactive role, never at the application, window or keyboard.
    pub fn is_reading_stop(
        node: &AccessibilityNode,
        role: AccessibilityElementRole,
        platform: DevicePlatform,
    ) -> bool {
        use AccessibilityElementRole as Role;
        match platform {
            DevicePlatform::Android => true,
            DevicePlatform::Ios => {
                !matches!(role, Role::Application | Role::Window | Role::Keyboard)
                    && (non_empty(node.label.as_deref()).is_some()
                        || non_empty(node.value.as_deref()).is_some()
                        || is_interactive(role))
            }
        }
    }

    /// A group with nothing a consumer can read: no text, identifier or signal trait, and not a
    /// reading stop. `standard` removes it and moves its children up.
    pub fn is_empty_wrapper(
        node: &AccessibilityNode,
        role: AccessibilityElementRole,
        is_stop: bool,
        _platform: DevicePlatform,
    ) -> bool {
        if !matches!(
            role,
            AccessibilityElementRole::Group | AccessibilityElementRole::Other
        ) || is_stop
        {
            return false;
        }
        // The role description names the kind ("Grupo" in a localized UIKit list), not content.
        let texts = [
            &node.label,
            &node.value,
            &node.help,
            &node.placeholder,
            &node.identifier,
        ];
        texts
            .iter()
            .all(|text| non_empty(text.as_deref()).is_none())
            && Self::trait_names(node, false).is_empty()
    }

    pub fn normalized(
        frame: &ScreenRect,
        viewport: &ScreenRect,
    ) -> Option<AccessibilityNormalizedFrame> {
        if !(viewport.width > 0.0 && viewport.height > 0.0) {
            return None;
        }
        Some(AccessibilityNormalizedFrame {
            x: Self::rounded((frame.x - viewport.x) / viewport.width),
            y: Self::rounded((frame.y - viewport.y) / viewport.height),
            width: Self::rounded(frame.width / viewport.width),
            height: Self::rounded(frame.height / viewport.height),
        })
    }

    /// Four decimals: 0.0001 of a 400 pt screen is 0.04 pt, far below a touch target.
    pub fn rounded(value: f64) -> f64 {
        (value * 10_000.0).round() / 10_000.0
    }

    /// The role description only when it says more than the role and traits already do. iOS gives
    /// one for every element ("button", "tab", "heading"); repeating it costs tokens on each node.
    /// A custom description (`accessibilityRoleDescription`, Android `roleDescription`) differs and
    /// stays.
    pub fn informative_role_description(
        value: Option<&str>,
        role: AccessibilityElementRole,
        traits: &[String],
    ) -> Option<String> {
        let value = non_empty(value)?;
        let key: String = value
            .to_lowercase()
            .chars()
            .filter(|c| !c.is_whitespace())
            .collect();
        let repeats = std::iter::once(role.as_str())
            .chain(traits.iter().map(String::as_str))
            .any(|known| known.to_lowercase() == key);
        (!repeats && !PLATFORM_DEFAULT_ROLE_DESCRIPTIONS.contains(&key.as_str())).then_some(value)
    }
}

fn is_interactive(role: AccessibilityElementRole) -> bool {
    use AccessibilityElementRole as Role;
    matches!(
        role,
        Role::Button
            | Role::Link
            | Role::TextField
            | Role::SearchField
            | Role::Switch
            | Role::Checkbox
            | Role::RadioButton
            | Role::Slider
            | Role::Picker
            | Role::Tab
            | Role::Key
    )
}

fn non_empty(value: Option<&str>) -> Option<String> {
    value.filter(|value| !value.is_empty()).map(str::to_owned)
}

/// Nothing but horizontal white space.
fn is_blank(value: Option<&str>) -> bool {
    value.is_none_or(|value| {
        value
            .chars()
            .all(|c| c == '\t' || c == '\u{200B}' || (c.is_whitespace() && !is_line_break(c)))
    })
}

fn is_line_break(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{B}' | '\u{C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

fn positive(count: usize) -> Option<usize> {
    (count > 0).then_some(count)
}
