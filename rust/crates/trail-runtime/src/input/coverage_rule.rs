//! The one rule for "is this element covered?": the tap targeting and the canonical accessibility
//! tree's `standard` detail both ask it, so a tap refused as `covered` and an element the tree
//! leaves out as covered are the same element.
//!
//! Elements come in source pre-order, where later means drawn on top (the usual hit-test rule). An
//! element is covered when a later element outside its own subtree, one that takes input, holds the
//! point that would activate it (its activation point, or the center of its frame).
//!
//! Two surfaces cover as one piece, so the cover is what the eye sees: the system keyboard (every
//! element of it, by identity: `keyboard_members`, joined by `joining_keyboard`) and a bar of
//! sibling tabs. A tab bar draws its background across the gaps between its tabs (a production
//! app's glass tab bar, iOS 26) and that background is in no accessibility tree, nor in the
//! platform hit-test (measured: the hit-test at a button under the glass bar answers the button).
//! So each tab covers with the box that joins it to its sibling tabs.
//!
//! A bar of fixed chrome (`marking_bars`) covers with its whole frame, and covers what scrolls
//! under it even when the tree lists it first: iOS lists a navigation bar before the content it is
//! drawn over (measured on the native sample, iOS 27.2: a row scrolled under the inline title bar
//! was "actionable" and the tap landed on the bar).

use std::collections::{HashMap, HashSet};

use crate::screen::{ScreenPoint, ScreenRect};

#[derive(Debug, Clone, PartialEq)]
pub struct CoverageItem {
    /// `None` when the source gave no frame: such an element neither covers nor is covered.
    pub frame: Option<ScreenRect>,
    pub activation_point: Option<ScreenPoint>,
    pub depth: usize,
    /// Takes input (an enabled control): only such an element can steal a tap.
    pub acts: bool,
    /// Members of one surface (the tabs of one bar) never cover each other.
    pub surface: Option<i64>,
    /// The area the element covers others with: its frame, or the joined surface's box.
    pub cover_frame: Option<ScreenRect>,
    /// A bar of fixed chrome (`marking_bars`): covers with its frame though it does not act itself.
    pub bar: bool,
}

impl CoverageItem {
    pub fn new(
        frame: Option<ScreenRect>,
        activation_point: Option<ScreenPoint>,
        depth: usize,
        acts: bool,
    ) -> Self {
        Self {
            frame,
            activation_point,
            depth,
            acts,
            surface: None,
            cover_frame: frame,
            bar: false,
        }
    }
}

/// One element as the keyboard identity reads it: structure and geometry only, never text.
#[derive(Debug, Clone, Default)]
pub struct KeyboardCandidate {
    /// Position of the parent in the same pre-order list.
    pub parent: Option<usize>,
    /// The platform's keyboard container (iOS `XCUIElementTypeKeyboard`/`AXKeyboard`, Android
    /// `*KeyboardView`): reserved to the system keyboard.
    pub is_keyboard: bool,
    /// A keyboard key (`XCUIElementTypeKey`/`AXKey`, or the `keyboardKey` trait).
    pub is_key: bool,
    pub is_window: bool,
    /// A control iOS draws beside the keyboard, known by its system accessibility identifier
    /// (`shift`, `dictation`, …). Never by its label: the globe's "Next keyboard" is a word in the
    /// device's language.
    pub is_known_control: bool,
    /// Where the element is drawn; `None` when the source gave no frame.
    pub frame: Option<ScreenRect>,
    /// No label, identifier or value: nothing a person or the agent could name it by.
    pub is_unnamed: bool,
}

/// Parent and subtree end of each item, from pre-order and depth.
#[derive(Debug, Clone)]
pub struct CoverageStructure {
    parent: Vec<Option<usize>>,
    /// One past the last item of each item's subtree.
    subtree_end: Vec<usize>,
}

impl CoverageStructure {
    pub fn new(items: &[CoverageItem]) -> Self {
        let mut parent = vec![None; items.len()];
        let mut subtree_end = vec![items.len(); items.len()];
        let mut stack: Vec<usize> = Vec::new();
        for position in 0..items.len() {
            while let Some(&last) = stack.last()
                && items[last].depth >= items[position].depth
            {
                subtree_end[last] = position;
                stack.pop();
            }
            parent[position] = stack.last().copied();
            stack.push(position);
        }
        Self {
            parent,
            subtree_end,
        }
    }

    /// `ancestor` holds `index` in its subtree (an item is not its own ancestor).
    pub fn is_ancestor(&self, ancestor: usize, index: usize) -> bool {
        ancestor < index && index < self.subtree_end[ancestor]
    }

    /// The child of `ancestor` on the path down to `index` (`index` itself when it is one).
    fn branch(&self, index: usize, ancestor: usize) -> Option<usize> {
        let mut current = index;
        while let Some(up) = self.parent[current] {
            if up == ancestor {
                return Some(current);
            }
            current = up;
        }
        None
    }
}

fn non_empty(frame: Option<&ScreenRect>) -> Option<&ScreenRect> {
    frame.filter(|f| !f.is_empty())
}

/// The surface number of the joined system keyboard (tab bars number from zero).
pub const KEYBOARD_SURFACE: i64 = -1;

/// The largest share of the screen's height a bar takes (a large-title navigation bar is about
/// 12%, a tab bar 10%; a section of a list is taller, or holds nothing of its own).
const BAR_MAXIMUM_HEIGHT_FRACTION: f64 = 0.25;
/// The smallest share of the screen's width a bar spans.
const BAR_MINIMUM_WIDTH_FRACTION: f64 = 0.5;
/// How close to the top or bottom edge a bar lies, as a share of the screen's height.
const BAR_EDGE_FRACTION: f64 = 0.2;

pub struct CoverageRule;

struct Bar {
    min_x: f64,
    min_y: f64,
    max_x: f64,
    max_y: f64,
    parent: usize,
    members: Vec<usize>,
}

impl CoverageRule {
    /// Joins each bar of sibling tabs into one surface: tabs of one parent laid on one row (their
    /// vertical ranges overlap), two or more of them, cover with the box around the row and stop
    /// covering each other. A flat React Native tree puts the segmented tabs at the top and the tab
    /// bar at the bottom under one parent: two rows, two bars. `tab_parent[i]` is the parent of
    /// item `i` when it is a tab, `None` otherwise.
    ///
    /// An item of the bar need not report the tab role: a production app's tab bar (React Native,
    /// iOS) reports some of its items as `button` once signed in, beside the others as `tab`.
    /// `parent[i]` (the parent of every item) lets such a sibling join a bar of two or more tabs
    /// when it acts, lies inside the bar's row (within its top and bottom) and overlaps no tab: an
    /// item beside the tabs, never content under the bar (taller than the row, or crossing a tab).
    pub fn joining_tab_bars(
        mut items: Vec<CoverageItem>,
        tab_parent: &[Option<usize>],
        parent: &[Option<usize>],
    ) -> Vec<CoverageItem> {
        if tab_parent.len() != items.len() {
            return items;
        }
        let mut bars: Vec<Bar> = Vec::new();
        for (position, tab_parent) in tab_parent.iter().enumerate() {
            let (Some(owner), Some(frame)) =
                (*tab_parent, non_empty(items[position].frame.as_ref()))
            else {
                continue;
            };
            let top = frame.y;
            let bottom = frame.y + frame.height;
            let existing = bars
                .iter_mut()
                .find(|b| b.parent == owner && top < b.max_y && bottom > b.min_y);
            if let Some(bar) = existing {
                bar.min_x = bar.min_x.min(frame.x);
                bar.min_y = bar.min_y.min(top);
                bar.max_x = bar.max_x.max(frame.x + frame.width);
                bar.max_y = bar.max_y.max(bottom);
                bar.members.push(position);
            } else {
                bars.push(Bar {
                    min_x: frame.x,
                    min_y: top,
                    max_x: frame.x + frame.width,
                    max_y: bottom,
                    parent: owner,
                    members: vec![position],
                });
            }
        }
        if parent.len() == items.len() {
            let tolerance = 1.0;
            for bar in bars.iter_mut().filter(|b| b.members.len() >= 2) {
                let tabs = bar.members.clone();
                for position in 0..items.len() {
                    if tab_parent[position].is_some()
                        || !items[position].acts
                        || parent[position] != Some(bar.parent)
                    {
                        continue;
                    }
                    let Some(frame) = non_empty(items[position].frame.as_ref()) else {
                        continue;
                    };
                    if !(frame.y >= bar.min_y - tolerance
                        && frame.y + frame.height <= bar.max_y + tolerance)
                    {
                        continue;
                    }
                    let crosses_tab = tabs.iter().any(|&tab| {
                        items[tab].frame.as_ref().is_some_and(|t| {
                            frame.x < t.x + t.width && t.x < frame.x + frame.width
                        })
                    });
                    if crosses_tab {
                        continue;
                    }
                    bar.min_x = bar.min_x.min(frame.x);
                    bar.max_x = bar.max_x.max(frame.x + frame.width);
                    bar.members.push(position);
                }
            }
        }
        for (number, bar) in bars.iter().enumerate() {
            if bar.members.len() < 2 {
                continue;
            }
            let Some(area) = bounding(bar.min_x, bar.min_y, bar.max_x, bar.max_y) else {
                continue;
            };
            for &position in &bar.members {
                items[position].surface = Some(number as i64);
                items[position].cover_frame = Some(area);
            }
        }
        items
    }

    /// Every element of the system keyboard, by identity, never by counting one-letter buttons: a
    /// keypad the app draws itself is content. The keyboard container and its whole subtree, any
    /// loose key (the host accessibility source gives keys with the application as parent and no
    /// container), and, in a window holding the keyboard container, the row iOS draws beside it: a
    /// known control identifier, or anything drawn from the keyboard's top edge down (the globe and
    /// dictation row sit under the keys; the input accessory bar sits above and stays content).
    /// Relies on pre-order: a parent always comes before its children.
    ///
    /// `keyboard_frame` is the keyboard as another read of the platform identified it (iOS: the
    /// automation view's keyboard container, when this is the screen reader's tree, which hangs the
    /// keyboard's unnamed parts loose beside its keys): an unnamed element inside it is part of the
    /// keyboard.
    pub fn keyboard_members(
        candidates: &[KeyboardCandidate],
        keyboard_frame: Option<&ScreenRect>,
    ) -> Vec<bool> {
        let mut members = vec![false; candidates.len()];
        for (position, candidate) in candidates.iter().enumerate() {
            let under_keyboard = candidate
                .parent
                .and_then(|p| members.get(p).copied())
                .unwrap_or(false);
            members[position] = candidate.is_keyboard || candidate.is_key || under_keyboard;
        }
        if !members.contains(&true) {
            return members;
        }
        if let Some(frame) = keyboard_frame {
            join_unnamed_parts(frame, candidates, &mut members);
        }
        let window = |position: usize| {
            let mut current = candidates[position].parent;
            let mut steps = 0;
            while let Some(parent) = current
                && parent < candidates.len()
                && steps < candidates.len()
            {
                if candidates[parent].is_window {
                    return Some(parent);
                }
                current = candidates[parent].parent;
                steps += 1;
            }
            None
        };
        // The top edge of the keyboard container in each window that holds one. A container with no
        // children (iOS 27 leaves an empty one where the keyboard is drawn, in the app's own
        // hierarchy) says nothing about its window: only a container that holds the keyboard does.
        let parents: HashSet<usize> = candidates.iter().filter_map(|c| c.parent).collect();
        let mut keyboard_top: HashMap<usize, f64> = HashMap::new();
        let mut keyboard_windows: HashSet<usize> = HashSet::new();
        for (position, candidate) in candidates.iter().enumerate() {
            if !(candidate.is_keyboard && parents.contains(&position)) {
                continue;
            }
            let Some(host) = window(position) else {
                continue;
            };
            keyboard_windows.insert(host);
            if let Some(frame) = non_empty(candidate.frame.as_ref()) {
                let top = keyboard_top.entry(host).or_insert(f64::INFINITY);
                *top = top.min(frame.y);
            }
        }
        if keyboard_windows.is_empty() {
            return members;
        }
        for (position, candidate) in candidates.iter().enumerate() {
            if members[position] || candidate.is_window {
                continue;
            }
            let Some(host) = window(position).filter(|h| keyboard_windows.contains(h)) else {
                continue;
            };
            let below_top = keyboard_top.get(&host).is_some_and(|&top| {
                non_empty(candidate.frame.as_ref()).is_some_and(|f| f.y >= top)
            });
            if candidate.is_known_control || below_top {
                members[position] = true;
            }
        }
        members
    }

    /// Joins the system keyboard into one surface: every member acts and covers with the box around
    /// the keyboard's frame and its drawn leaves (relies on pre-order and depth), and members never
    /// cover each other. A field under the keyboard is covered by "the keyboard", whichever key or
    /// suggestion sits on its point, and a gap between keys still lands on the keyboard.
    pub fn joining_keyboard(mut items: Vec<CoverageItem>, members: &[bool]) -> Vec<CoverageItem> {
        if members.len() != items.len() {
            return items;
        }
        let mut min_x = f64::INFINITY;
        let mut min_y = f64::INFINITY;
        let mut max_x = f64::NEG_INFINITY;
        let mut max_y = f64::NEG_INFINITY;
        // The box is the keyboard's own frame (a member whose parent is not one) and what is drawn
        // (leaves: keys, suggestions, the globe row). A group in between may report a frame far
        // past the keys (iOS 27's suggestion bar holds one 1244 pt high starting above the screen,
        // measured), which would cover everything.
        let mut ancestors: Vec<(usize, bool)> = Vec::new();
        for position in 0..items.len() {
            let depth = items[position].depth;
            while ancestors.last().is_some_and(|&(d, _)| d >= depth) {
                ancestors.pop();
            }
            let parent_is_member = ancestors.last().is_some_and(|&(_, member)| member);
            let is_leaf = items.get(position + 1).is_none_or(|next| next.depth <= depth);
            ancestors.push((depth, members[position]));
            if !(members[position] && (is_leaf || !parent_is_member)) {
                continue;
            }
            if let Some(frame) = non_empty(items[position].frame.as_ref()) {
                min_x = min_x.min(frame.x);
                min_y = min_y.min(frame.y);
                max_x = max_x.max(frame.x + frame.width);
                max_y = max_y.max(frame.y + frame.height);
            }
        }
        if !(min_x < max_x && min_y < max_y) {
            return items;
        }
        let Some(area) = bounding(min_x, min_y, max_x, max_y) else {
            return items;
        };
        for (item, &member) in items.iter_mut().zip(members) {
            if member {
                item.surface = Some(KEYBOARD_SURFACE);
                item.cover_frame = Some(area);
                item.acts = true;
            }
        }
        items
    }

    /// Marks the bars of fixed chrome: an element that does not act itself, lies as a band along
    /// the top or bottom edge of the screen (at most a quarter of its height, at least half its
    /// width, within a fifth of its height from the edge), holds a control in its own subtree (the
    /// title bar's buttons, the tab bar's tabs) and is not scrolled content: no container above it
    /// has children that run past the screen. Structure and geometry only, never text.
    ///
    /// What it fixes: the bar's background takes the touch across its whole frame, and that
    /// background is in no tree (the iOS 26 tab bar's glass, the navigation bar under its title). A
    /// row of a list (groups around its button) lies in such a container, and a section of a list
    /// on the iOS host tree holds no children (its rows are its siblings): neither is a bar.
    pub fn marking_bars(mut items: Vec<CoverageItem>, viewport: &ScreenRect) -> Vec<CoverageItem> {
        if !(viewport.width > 0.0 && viewport.height > 0.0) {
            return items;
        }
        let structure = CoverageStructure::new(&items);
        let mut overflowing: HashSet<usize> = HashSet::new();
        for (position, item) in items.iter().enumerate() {
            if let (Some(parent), Some(frame)) = (
                structure.parent[position],
                non_empty(item.frame.as_ref()),
            ) && runs_past(frame, viewport)
            {
                overflowing.insert(parent);
            }
        }
        // Inside scrolled content at any depth: under a container whose children run past the
        // screen (a row's nested wrapper groups have one child each, so the parent alone is not
        // enough). Pre-order puts a parent before its children.
        let mut scrolled = vec![false; items.len()];
        for position in 0..items.len() {
            if let Some(parent) = structure.parent[position] {
                scrolled[position] = scrolled[parent] || overflowing.contains(&parent);
            }
        }
        for position in 0..items.len() {
            if items[position].acts || scrolled[position] {
                continue;
            }
            let Some(frame) = items[position].frame else {
                continue;
            };
            if !is_band(&frame, viewport) {
                continue;
            }
            let end = structure.subtree_end[position];
            if !(end > position + 1 && items[position + 1..end].iter().any(|i| i.acts)) {
                continue;
            }
            items[position].cover_frame = Some(Self::edge_frame(&frame, viewport));
            items[position].bar = true;
        }
        items
    }

    /// A bar covers through to its edge of the screen: the strip between a title bar and the top is
    /// the status bar (another process, in no app tree; a tap there scrolls the list to the top),
    /// the strip under a tab bar is the home indicator's. Measured on iOS 27.2: the title bar's
    /// frame starts at y 62 under a 62 pt status bar.
    pub fn edge_frame(frame: &ScreenRect, viewport: &ScreenRect) -> ScreenRect {
        let top = frame.y + frame.height / 2.0 < viewport.y + viewport.height / 2.0;
        let min_y = if top { viewport.y } else { frame.y };
        let max_y = if top {
            frame.y + frame.height
        } else {
            viewport.y + viewport.height
        };
        ScreenRect::new(frame.x, min_y, frame.width, (max_y - min_y).max(0.0)).unwrap_or(*frame)
    }

    /// The tab surface held in a bar's subtree, when the bar is a tab bar's container.
    pub fn surface_in_subtree(
        index: usize,
        items: &[CoverageItem],
        structure: &CoverageStructure,
    ) -> Option<i64> {
        if index >= items.len() {
            return None;
        }
        items[index + 1..structure.subtree_end[index]]
            .iter()
            .filter_map(|i| i.surface)
            .find(|&s| s != KEYBOARD_SURFACE)
    }

    /// The point a touch on the element lands on: its activation point, or the center of its frame.
    pub fn touch_point(item: &CoverageItem) -> Option<ScreenPoint> {
        item.activation_point
            .or_else(|| non_empty(item.frame.as_ref()).map(ScreenRect::center))
    }

    /// The index of the first element drawn over `index` at its activation point, if any: a later
    /// element that acts or is a bar, outside the element's subtree; else a bar listed earlier
    /// whose parent holds the element too, in a branch that runs on past the bar's strip (the bar
    /// and the content drawn under it are siblings in one container, as a navigation stack lays
    /// them out), never one of the element's own ancestors. A branch that fits inside the bar's
    /// strip (a toast, a badge) is drawn on the bar, not under it. A bar's own control is never
    /// covered by content drawn under that bar. `structure` is `CoverageStructure::new(items)`,
    /// built once by a caller that asks for many elements.
    pub fn covering_index(
        index: usize,
        items: &[CoverageItem],
        structure: &CoverageStructure,
        activation: Option<ScreenPoint>,
    ) -> Option<usize> {
        let element = items.get(index)?;
        element.frame.as_ref()?;
        let point = activation.or_else(|| Self::touch_point(element))?;
        let holds = |candidate: &CoverageItem| {
            let Some(area) = non_empty(candidate.cover_frame.as_ref()) else {
                return false;
            };
            if candidate.surface.is_some() && candidate.surface == element.surface {
                return false;
            }
            point.x >= area.x
                && point.x < area.x + area.width
                && point.y >= area.y
                && point.y < area.y + area.height
        };
        // `bar`, listed before `other`, is drawn over it: `other` lies in a sibling branch of the
        // bar laid out under the whole bar.
        let is_drawn = |bar: usize, other: usize| {
            if !(bar < other && items[bar].bar) || structure.is_ancestor(bar, other) {
                return false;
            }
            let Some(parent) = structure.parent[bar].filter(|&p| structure.is_ancestor(p, other))
            else {
                return false;
            };
            let (Some(area), Some(branch)) = (
                items[bar].cover_frame.as_ref(),
                structure.branch(other, parent),
            ) else {
                return false;
            };
            // Content runs on past the bar (a scroll view under it, or one cut right below it); a
            // branch that fits inside the bar's strip (a toast, a badge) is drawn on it instead.
            items[branch]
                .frame
                .as_ref()
                .is_some_and(|f| !holds_frame(area, f))
        };
        // The bar the element belongs to, when it is a bar's control: content scrolled under that
        // bar is drawn beneath it and cannot cover it, though the tree lists it later.
        let mut own_bar = structure.parent[index];
        while let Some(current) = own_bar {
            if items[current].bar {
                break;
            }
            own_bar = structure.parent[current];
        }
        // Skip the element's own subtree: its content is the element.
        for later in structure.subtree_end[index]..items.len() {
            let candidate = &items[later];
            if (candidate.acts || candidate.bar)
                && holds(candidate)
                && !own_bar.is_some_and(|bar| is_drawn(bar, later))
            {
                return Some(later);
            }
        }
        (0..index)
            .rev()
            .find(|&earlier| is_drawn(earlier, index) && holds(&items[earlier]))
    }
}

fn bounding(min_x: f64, min_y: f64, max_x: f64, max_y: f64) -> Option<ScreenRect> {
    ScreenRect::new(min_x, min_y, max_x - min_x, max_y - min_y).ok()
}

/// The keyboard's unnamed parts the screen reader's tree hangs loose beside its keys (iOS 27.2
/// assistive read: the three suggestion buttons right above the keys and the area under them, all
/// with no name, under the application): an element with no label, identifier or value, with no
/// children, whose frame lies inside the keyboard's frame (2 pt slack). The keyboard's frame comes
/// from the platform's own identity of the keyboard, never from where the keys happen to be. A
/// named element under the keyboard is the app's (a row the keyboard hides) and stays content,
/// covered by the keyboard; so does a bar above it ("Done").
fn join_unnamed_parts(
    keyboard_frame: &ScreenRect,
    candidates: &[KeyboardCandidate],
    members: &mut [bool],
) {
    if keyboard_frame.is_empty() {
        return;
    }
    let slack = 2.0;
    // Only leaves: an unnamed app group under the keyboard (a toolbar) may hold named controls, and
    // a member hides its whole subtree from the lean tree.
    let parents: HashSet<usize> = candidates.iter().filter_map(|c| c.parent).collect();
    for (position, candidate) in candidates.iter().enumerate() {
        if members[position] || !candidate.is_unnamed || parents.contains(&position) {
            continue;
        }
        let Some(frame) = non_empty(candidate.frame.as_ref()) else {
            continue;
        };
        if frame.x >= keyboard_frame.x - slack
            && frame.y >= keyboard_frame.y - slack
            && frame.x + frame.width <= keyboard_frame.x + keyboard_frame.width + slack
            && frame.y + frame.height <= keyboard_frame.y + keyboard_frame.height + slack
        {
            members[position] = true;
        }
    }
}

fn is_band(frame: &ScreenRect, viewport: &ScreenRect) -> bool {
    if frame.is_empty()
        || frame.height > viewport.height * BAR_MAXIMUM_HEIGHT_FRACTION
        || frame.width < viewport.width * BAR_MINIMUM_WIDTH_FRACTION
    {
        return false;
    }
    let edge = viewport.height * BAR_EDGE_FRACTION;
    frame.y <= viewport.y + edge || frame.y + frame.height >= viewport.y + viewport.height - edge
}

/// A frame that crosses an edge of the screen (1 pt of slack): content larger than what shows.
fn runs_past(frame: &ScreenRect, viewport: &ScreenRect) -> bool {
    let slack = 1.0;
    frame.y < viewport.y - slack
        || frame.x < viewport.x - slack
        || frame.y + frame.height > viewport.y + viewport.height + slack
        || frame.x + frame.width > viewport.x + viewport.width + slack
}

fn holds_frame(outer: &ScreenRect, inner: &ScreenRect) -> bool {
    let slack = 1.0;
    inner.x >= outer.x - slack
        && inner.y >= outer.y - slack
        && inner.x + inner.width <= outer.x + outer.width + slack
        && inner.y + inner.height <= outer.y + outer.height + slack
}
