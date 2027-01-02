//! Scrolling until an element: the algorithm over a list and a carousel kept in memory.

use crate::support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use support::{AdvancingClock, rect};
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::*;

const LIST_APP: &str = "app.fixture";
const CAROUSEL_APP: &str = "app.carousel";
const SCREEN_HEIGHT: f64 = 200.0;
const LIST_HEIGHT: f64 = 200.0;
const ROW_HEIGHT: f64 = 20.0;
const KEYBOARD_TOP: f64 = 130.0;

fn detail<'e>(error: &'e TrailError, key: &str) -> Option<&'e str> {
    error.detail_value(key)
}

fn value_query(value: &str) -> ElementQuery {
    ElementQuery::new(ElementQueryFields { value: Some(value.to_owned()), ..ElementQueryFields::default() }).unwrap()
}

fn actionable(value: &str) -> ElementWaitCondition {
    ElementWaitCondition::new(value_query(value), ElementWaitUntil::Actionable, None).unwrap()
}

fn scroll_request(
    until: Option<ElementWaitCondition>,
    direction: ScrollDirection,
    max_swipes: u32,
    timeout_milliseconds: u64,
) -> TrailResult<ScrollRequest> {
    ScrollRequest::new(None, until, direction, None, max_swipes, timeout_milliseconds, None)
}

fn default_request() -> TrailResult<ScrollRequest> {
    scroll_request(
        None,
        ScrollDirection::Auto,
        ScrollRequest::DEFAULT_MAX_SWIPES,
        ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
    )
}

fn geometry() -> ScreenGeometry {
    ScreenGeometry::new(rect(0.0, 0.0, 100.0, SCREEN_HEIGHT), None, 2.0, None, None, None).unwrap()
}

fn build(
    application_id: &str,
    snapshot_id: String,
    reads: u64,
    nodes: Vec<PlatformPerceptionNode>,
) -> Arc<PerceptionSnapshot> {
    let observation = PlatformPerceptionObservation::new(application_id, geometry(), nodes);
    let request = PerceptionRequest::new(application_id).unwrap();
    let provenance = PerceptionProvenance {
        snapshot_id,
        device_id: DeviceId::new(DeviceNamespace::IosSimulator, "device").unwrap(),
        session_id: "session".to_owned(),
        generation: 1,
        mutation_sequence: reads,
        captured_at_monotonic_nanoseconds: reads,
    };
    Arc::new(PerceptionSnapshotBuilder::build(observation, &request, provenance).unwrap())
}

fn node(
    index: usize,
    parent: Option<usize>,
    role: PerceptionRole,
    platform_role: &str,
    frame: ScreenRect,
) -> PlatformPerceptionNode {
    PlatformPerceptionNode::new(index, parent, role, platform_role, frame, true)
}

fn labelled(mut node: PlatformPerceptionNode, label: String) -> PlatformPerceptionNode {
    node.label = Some(label);
    node
}

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Ios,
    Android,
}

struct ListState {
    offset: f64,
    gestures: Vec<ScrollGesture>,
    idle_swipes: usize,
    reads: u64,
}

/// A list of 20 pt rows in a 100×200 pt screen whose list fills the screen. `Ios` keeps every row
/// in the tree and reports no scroll flags; `Android` keeps only the rows on screen and reports
/// `can_scroll_forward/backward`, like a RecyclerView.
struct ScrollingList {
    rows: usize,
    mode: Mode,
    container_role: PerceptionRole,
    tab_bar: bool,
    /// Keys drawn over the lower part of the list; a finger that starts on one moves nothing.
    keyboard: bool,
    /// The list keeps going after the finger leaves, further the faster it moved.
    momentum: bool,
    /// The list sits in a larger scroller already at its end (a screen whose title collapsed).
    collapsed_title: bool,
    /// Rows straight under the application root, no list node (React Native on the iOS host).
    flat: bool,
    state: Mutex<ListState>,
    /// The hit-test answers in order; `None` when the list cannot hit-test.
    probes: Option<Box<dyn Fn() -> ElementCoverage + Send + Sync>>,
}

impl ScrollingList {
    fn new(rows: usize, mode: Mode) -> Self {
        Self {
            rows,
            mode,
            container_role: PerceptionRole::List,
            tab_bar: false,
            keyboard: false,
            momentum: false,
            collapsed_title: false,
            flat: false,
            state: Mutex::new(ListState { offset: 0.0, gestures: Vec::new(), idle_swipes: 0, reads: 0 }),
            probes: None,
        }
    }

    fn offset(self, offset: f64) -> Self {
        self.state.lock().unwrap().offset = offset;
        self
    }

    fn container_role(mut self, role: PerceptionRole) -> Self {
        self.container_role = role;
        self
    }

    fn tab_bar(mut self) -> Self {
        self.tab_bar = true;
        self
    }

    fn keyboard(mut self) -> Self {
        self.keyboard = true;
        self
    }

    fn collapsed_title(mut self) -> Self {
        self.collapsed_title = true;
        self
    }

    fn momentum(mut self) -> Self {
        self.momentum = true;
        self
    }

    fn flat(mut self) -> Self {
        self.flat = true;
        self
    }

    fn gestures(&self) -> Vec<ScrollGesture> {
        self.state.lock().unwrap().gestures.clone()
    }

    fn swipe_count(&self) -> usize {
        self.state.lock().unwrap().gestures.len()
    }

    fn idle_swipes(&self) -> usize {
        self.state.lock().unwrap().idle_swipes
    }

    fn max_offset(&self) -> f64 {
        (self.rows as f64 * ROW_HEIGHT - LIST_HEIGHT).max(0.0)
    }

    fn snapshot(&self) -> Arc<PerceptionSnapshot> {
        let (offset, reads) = {
            let mut state = self.state.lock().unwrap();
            state.reads += 1;
            (state.offset, state.reads)
        };
        let mut nodes =
            vec![node(0, None, PerceptionRole::Application, "Application", rect(0.0, 0.0, 100.0, SCREEN_HEIGHT))];
        if !self.flat {
            let platform_role = if self.container_role == PerceptionRole::List { "RecyclerView" } else { "View" };
            let mut top = 0.0;
            if self.collapsed_title {
                let frame = rect(0.0, 0.0, 100.0, LIST_HEIGHT);
                let mut screen = node(1, Some(0), PerceptionRole::ScrollView, "ScrollView", frame);
                screen.scrollable = Some(true);
                screen.can_scroll_forward = Some(false);
                screen.can_scroll_backward = Some(false);
                nodes.push(screen);
                top = 10.0;
            }
            let frame = rect(0.0, top, 100.0, LIST_HEIGHT - top);
            let mut list = node(nodes.len(), Some(nodes.len() - 1), self.container_role, platform_role, frame);
            let reports = self.mode == Mode::Android && self.container_role == PerceptionRole::List;
            list.scrollable = reports.then_some(true);
            list.can_scroll_forward = reports.then_some(offset < self.max_offset());
            list.can_scroll_backward = reports.then_some(offset > 0.0);
            nodes.push(list);
        }
        for row in 0..self.rows {
            let y = row as f64 * ROW_HEIGHT - offset;
            if self.mode == Mode::Android && (y + ROW_HEIGHT <= 0.0 || y >= LIST_HEIGHT) {
                continue;
            }
            let parent = if self.flat { 0 } else { 1 + usize::from(self.collapsed_title) };
            let row_node =
                node(nodes.len(), Some(parent), PerceptionRole::Button, "Button", rect(0.0, y, 100.0, ROW_HEIGHT));
            nodes.push(labelled(row_node, format!("Row {row}")));
        }
        if self.tab_bar {
            let tab = node(nodes.len(), Some(0), PerceptionRole::Tab, "Tab", rect(0.0, 180.0, 100.0, 20.0));
            nodes.push(labelled(tab, "Home".to_owned()));
        }
        if self.keyboard {
            for (column, letter) in ["q", "w", "e", "r"].into_iter().enumerate() {
                let frame = rect(column as f64 * 25.0, KEYBOARD_TOP, 25.0, SCREEN_HEIGHT - KEYBOARD_TOP);
                let key = node(nodes.len(), Some(0), PerceptionRole::Key, "Key", frame);
                nodes.push(labelled(key, letter.to_owned()));
            }
        }
        build(LIST_APP, format!("scroll-{reads}"), reads, nodes)
    }
}

#[async_trait]
impl ScrollSurface for ScrollingList {
    async fn read(&self) -> TrailResult<Arc<PerceptionSnapshot>> {
        Ok(self.snapshot())
    }

    async fn swipe(
        &self,
        gesture: ScrollGesture,
        before: &Arc<PerceptionSnapshot>,
    ) -> TrailResult<Option<Arc<PerceptionSnapshot>>> {
        let max_offset = self.max_offset();
        let mut state = self.state.lock().unwrap();
        assert_eq!(before.snapshot_id, format!("scroll-{}", state.reads), "a swipe is decided on the last reading");
        state.gestures.push(gesture);
        let on_a_key = self.keyboard && gesture.from.y * SCREEN_HEIGHT >= KEYBOARD_TOP;
        let delta = if on_a_key { 0.0 } else { (gesture.from.y - gesture.to.y) * SCREEN_HEIGHT };
        // As measured on a phone: doubling the duration cuts what the list runs on its own to a sixth.
        let run_on = if self.momentum { 0.9 * (350.0 / gesture.duration.milliseconds as f64).powf(2.5) } else { 0.0 };
        let next = max_offset.min((state.offset + delta * (1.0 + run_on)).max(0.0));
        if next == state.offset {
            state.idle_swipes += 1;
        }
        state.offset = next;
        Ok(None)
    }

    async fn probe_coverage(&self, _grounding: GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        Ok(self.probes.as_ref().map(|probe| probe()))
    }
}

/// A horizontal carousel of 100 pt pages (3 items each) in a 100×200 pt screen that snaps: a swipe
/// longer than half a page flings two pages, a shorter one past 15 pt moves one.
struct PagingCarousel {
    pages: usize,
    state: Mutex<(usize, Vec<ScrollGesture>, u64)>,
}

impl PagingCarousel {
    fn new(pages: usize) -> Self {
        Self { pages, state: Mutex::new((0, Vec::new(), 0)) }
    }

    fn page(&self) -> usize {
        self.state.lock().unwrap().0
    }

    fn gestures(&self) -> Vec<ScrollGesture> {
        self.state.lock().unwrap().1.clone()
    }
}

#[async_trait]
impl ScrollSurface for PagingCarousel {
    async fn read(&self) -> TrailResult<Arc<PerceptionSnapshot>> {
        let (page, reads) = {
            let mut state = self.state.lock().unwrap();
            state.2 += 1;
            (state.0, state.2)
        };
        let mut nodes = vec![
            node(0, None, PerceptionRole::Application, "Application", rect(0.0, 0.0, 100.0, 200.0)),
            node(1, Some(0), PerceptionRole::ScrollView, "AXScrollArea", rect(0.0, 50.0, 100.0, 40.0)),
        ];
        for item in 0..self.pages * 3 {
            let x = (item / 3) as f64 * 100.0 + (item % 3) as f64 * 33.0 - page as f64 * 100.0;
            let button = node(nodes.len(), Some(1), PerceptionRole::Button, "AXButton", rect(x, 50.0, 30.0, 40.0));
            nodes.push(labelled(button, format!("Item {}-{}", item / 3, item % 3)));
        }
        Ok(build(CAROUSEL_APP, format!("carousel-{reads}"), reads, nodes))
    }

    async fn swipe(
        &self,
        gesture: ScrollGesture,
        _before: &Arc<PerceptionSnapshot>,
    ) -> TrailResult<Option<Arc<PerceptionSnapshot>>> {
        let mut state = self.state.lock().unwrap();
        state.1.push(gesture);
        let delta = (gesture.from.x - gesture.to.x) * 100.0;
        let step: i64 = if delta.abs() > 50.0 {
            2
        } else if delta.abs() > 15.0 {
            1
        } else {
            0
        };
        let moved = state.0 as i64 + if delta > 0.0 { step } else { -step };
        state.0 = moved.clamp(0, self.pages as i64 - 1) as usize;
        Ok(None)
    }

    async fn probe_coverage(&self, _grounding: GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        Ok(None)
    }
}

async fn run_on(
    surface: &dyn ScrollSurface,
    request: &ScrollRequest,
    application_id: &str,
    deadline: u64,
) -> TrailResult<ScrollResult> {
    ScrollEngine::run(request, application_id, deadline, &AdvancingClock::default(), surface).await
}

async fn run(
    list: &ScrollingList,
    until: &str,
    direction: ScrollDirection,
    max_swipes: u32,
) -> TrailResult<ScrollResult> {
    let request =
        scroll_request(Some(actionable(until)), direction, max_swipes, ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS)
            .unwrap();
    run_on(list, &request, LIST_APP, 60_000_000_000).await
}

#[test]
fn a_request_refuses_disappears_and_out_of_range_limits() {
    let disappears = ElementWaitCondition::new(value_query("Row 3"), ElementWaitUntil::Disappears, None).unwrap();
    let timeout = ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS;
    assert!(scroll_request(Some(disappears), ScrollDirection::Auto, 10, timeout).is_err());
    assert!(scroll_request(None, ScrollDirection::Auto, 0, timeout).is_err());
    assert!(scroll_request(None, ScrollDirection::Auto, ScrollRequest::MAXIMUM_SWIPES + 1, timeout).is_err());
    assert!(scroll_request(None, ScrollDirection::Auto, 10, 0).is_err());
    assert!(
        InputActionRequest::new(
            "0f8b6a4e-1c2d-4e5f-8a9b-0c1d2e3f4a5b",
            InputAction::Physical(PhysicalInputAction::Home),
            InputCompletionPolicy::dispatch(),
            true,
            None,
            false,
        )
        .is_err()
    );
    let request = default_request().unwrap();
    assert_eq!(request.direction, ScrollDirection::Auto);
    assert_eq!(request.max_swipes, 10);
}

#[tokio::test]
async fn already_actionable_no_swipe() {
    let list = ScrollingList::new(30, Mode::Ios);
    let result = run(&list, "Row 2", ScrollDirection::Auto, 10).await.unwrap();
    assert_eq!(result.outcome.swipes, 0);
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
    assert_eq!(list.swipe_count(), 0);
}

#[tokio::test]
async fn an_unconfirmed_row_is_centred_only_when_clipped_by_the_list() {
    for clipped in [false, true] {
        // At offset 14, row 10 spans 186...206 and its centre is still on screen.
        let mut list = ScrollingList::new(30, Mode::Ios).offset(if clipped { 14.0 } else { 0.0 });
        let probes = Arc::new(AtomicUsize::new(0));
        let counted = probes.clone();
        list.probes = Some(Box::new(move || {
            let count = counted.fetch_add(1, Ordering::SeqCst) + 1;
            if count == 1 { ElementCoverage::Unconfirmed } else { ElementCoverage::Clear }
        }));
        let request = scroll_request(
            Some(actionable(if clipped { "Row 10" } else { "Row 2" })),
            ScrollDirection::Auto,
            ScrollRequest::DEFAULT_MAX_SWIPES,
            ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
        )
        .unwrap();
        let result = run_on(&list, &request, LIST_APP, 10_000_000_000).await.unwrap();
        assert_eq!(
            result.element.map(|element| element.state),
            Some(ElementWaitState::Actionable),
            "clipped {clipped}"
        );
        assert_eq!(probes.load(Ordering::SeqCst), 2, "clipped {clipped}");
        assert_eq!(list.swipe_count(), usize::from(clipped), "clipped {clipped}");
    }
}

#[tokio::test]
async fn a_row_under_another_screen_is_waited_for_without_a_swipe() {
    let mut list = ScrollingList::new(30, Mode::Ios);
    let probes = Arc::new(AtomicUsize::new(0));
    let counted = probes.clone();
    list.probes = Some(Box::new(move || {
        if counted.fetch_add(1, Ordering::SeqCst) < 3 { ElementCoverage::UnderScreen } else { ElementCoverage::Clear }
    }));
    let result = run(&list, "Row 2", ScrollDirection::Auto, 10).await.unwrap();
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
    assert_eq!((probes.load(Ordering::SeqCst), list.swipe_count()), (4, 0));

    list.probes = Some(Box::new(|| ElementCoverage::UnderScreen));
    let error = run(&list, "Row 2", ScrollDirection::Auto, 10).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
    assert_eq!(error.detail_value("cause"), Some("another screen"));
    assert_eq!(list.swipe_count(), 0);
}

#[tokio::test]
async fn a_target_below_the_fold_auto_scrolls_down_inside_the_list_until_it_is_actionable() {
    let list = ScrollingList::new(40, Mode::Ios);
    let result = run(&list, "Row 25", ScrollDirection::Auto, 10).await.unwrap();
    assert!(result.outcome.swipes > 0);
    assert_eq!(result.outcome.direction, ScrollDirection::Down);
    assert!(!result.outcome.reached_end);
    assert!(result.outcome.container_id.is_some());
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
    // The finger travels up inside the list, never on the screen edge.
    let first = *list.gestures().first().unwrap();
    assert!(first.from.y > first.to.y);
    assert!(first.from.y < 1.0 && first.to.y > 0.0);
}

/// A list that keeps going after the finger must not carry a row past the screen between two pages.
#[tokio::test]
async fn a_list_with_momentum_skips_no_row_between_two_pages() {
    for row in 10..20 {
        let list = ScrollingList::new(40, Mode::Android).momentum();
        let result = run(&list, &format!("Row {row}"), ScrollDirection::Down, 20).await.unwrap();
        assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable), "Row {row}");
    }
}

#[test]
fn a_collapsed_title_yields_to_the_list_only_when_it_can_move_in_the_requested_direction() {
    for (offset, direction, expected) in [
        (0.0, ScrollDirection::Down, "node-2"),
        (0.0, ScrollDirection::Up, "node-1"),
        (600.0, ScrollDirection::Up, "node-2"),
        (600.0, ScrollDirection::Down, "node-1"),
    ] {
        let list = ScrollingList::new(40, Mode::Android).collapsed_title().offset(offset);
        let snapshot = list.snapshot();
        let mut state = ScrollRunState::new(default_request().unwrap());
        assert_eq!(state.container(&snapshot, None).unwrap().unwrap().element_id, "node-1");
        let chosen = state.container_for_direction(&snapshot, direction).unwrap();
        assert_eq!(chosen.element_id, expected, "{direction:?} at {offset}");
        assert_eq!(state.resolved_container(&list.snapshot()).unwrap().element_id, expected);
    }
}

#[test]
fn an_explicit_outer_scroller_keeps_the_collapsed_title_even_when_the_list_can_move() {
    let snapshot = ScrollingList::new(40, Mode::Android).collapsed_title().offset(200.0).snapshot();
    let mut request = default_request().unwrap();
    request.within = Some(
        ElementQuery::new(ElementQueryFields { role: Some(PerceptionRole::ScrollView), ..Default::default() }).unwrap(),
    );
    let mut state = ScrollRunState::new(request);
    assert_eq!(state.container(&snapshot, None).unwrap().unwrap().element_id, "node-1");
    for direction in [ScrollDirection::Down, ScrollDirection::Up] {
        assert_eq!(state.container_for_direction(&snapshot, direction).unwrap().element_id, "node-1");
    }
    assert_eq!(state.resolved_container(&snapshot).unwrap().element_id, "node-1");
}

/// The screen's own scroller is at its end once its title collapsed; the list inside it is not.
#[tokio::test]
async fn a_list_inside_a_scroller_at_its_end_still_scrolls() {
    let list = ScrollingList::new(40, Mode::Android).collapsed_title();
    let result = run(&list, "Row 25", ScrollDirection::Auto, 10).await.unwrap();
    assert_eq!(result.outcome.direction, ScrollDirection::Down);
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));

    let list = ScrollingList::new(20, Mode::Android).collapsed_title();
    let error = run(&list, "Row 99", ScrollDirection::Auto, 50).await.unwrap_err();
    assert_eq!(detail(&error, "reason"), Some("end_of_list"));
    assert_eq!(list.idle_swipes(), 0);
}

#[tokio::test]
async fn a_target_above_auto_scrolls_up() {
    let list = ScrollingList::new(40, Mode::Ios).offset(500.0);
    let result = run(&list, "Row 1", ScrollDirection::Auto, 10).await.unwrap();
    assert_eq!(result.outcome.direction, ScrollDirection::Up);
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
}

#[tokio::test]
async fn android_the_end_comes_from_can_scroll_forward_auto_turns_back_once_then_end_of_list() {
    let list = ScrollingList::new(20, Mode::Android);
    let error = run(&list, "Row 99", ScrollDirection::Auto, 50).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    assert_eq!(detail(&error, "reason"), Some("end_of_list"));
    assert_eq!(detail(&error, "direction"), Some("up"));
    // Down to the end and back to the top; no swipe wasted at either end.
    let gestures = list.gestures();
    assert!(gestures.iter().any(|gesture| gesture.from.y > gesture.to.y));
    assert!(gestures.iter().any(|gesture| gesture.from.y < gesture.to.y));
    assert_eq!(list.idle_swipes(), 0);
}

#[tokio::test]
async fn ios_a_swipe_that_moved_nothing_read_twice_is_the_end() {
    let list = ScrollingList::new(20, Mode::Ios);
    let error = run(&list, "Row 99", ScrollDirection::Auto, 50).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    assert_eq!(detail(&error, "reason"), Some("end_of_list"));
    // The bottom takes a second idle swipe through the central band (a fixed bar could have eaten
    // the first); the top, once that was tried, takes one.
    assert_eq!(list.idle_swipes(), 3);
}

#[tokio::test]
async fn a_fixed_direction_does_not_turn_back() {
    let list = ScrollingList::new(20, Mode::Android);
    let error = run(&list, "Row 99", ScrollDirection::Down, 50).await.unwrap_err();
    assert_eq!(detail(&error, "reason"), Some("end_of_list"));
    assert_eq!(detail(&error, "direction"), Some("down"));
    assert!(list.gestures().iter().all(|gesture| gesture.from.y > gesture.to.y));
}

#[tokio::test]
async fn max_swipes_ends_with_max_swipes_and_the_count() {
    let list = ScrollingList::new(200, Mode::Ios);
    let error = run(&list, "Row 150", ScrollDirection::Auto, 2).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    assert_eq!(detail(&error, "reason"), Some("max_swipes"));
    assert_eq!(detail(&error, "swipes"), Some("2"));
}

#[tokio::test]
async fn nothing_that_scrolls_scroll_container_not_found_no_blind_swipe() {
    let list = ScrollingList::new(5, Mode::Ios).container_role(PerceptionRole::Other);
    let error = run(&list, "Row 99", ScrollDirection::Auto, 10).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ScrollContainerNotFound);
    assert_eq!(list.swipe_count(), 0);
}

#[tokio::test]
async fn ios_a_group_whose_rows_run_past_the_screen_is_the_container_when_nothing_says_it_scrolls() {
    let list = ScrollingList::new(40, Mode::Ios).container_role(PerceptionRole::Other);
    let result = run(&list, "Row 25", ScrollDirection::Auto, 10).await.unwrap();
    assert!(result.outcome.swipes > 0);
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
}

#[tokio::test]
async fn react_native_on_ios_rows_flat_under_the_app_root_the_root_is_the_last_container() {
    let list = ScrollingList::new(40, Mode::Ios).flat();
    let result = run(&list, "Row 25", ScrollDirection::Auto, 10).await.unwrap();
    assert!(result.outcome.swipes > 0);
    assert_eq!(result.outcome.container_id.as_deref(), Some("node-0"));
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
}

#[tokio::test]
async fn a_target_under_the_tab_bar_is_moved_to_the_middle_of_the_clear_band_by_one_slow_swipe() {
    // Row 9 sits at y 180–200, under the tab bar drawn after the list.
    let list = ScrollingList::new(40, Mode::Ios).tab_bar();
    let result = run(&list, "Row 9", ScrollDirection::Auto, 10).await.unwrap();
    assert_eq!(result.outcome.swipes, 1);
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
    let gesture = *list.gestures().first().unwrap();
    // Its centre (190) to the band's centre (100): 90 pt, not a page, and slow.
    assert!(((gesture.from.y - gesture.to.y) - 90.0 / SCREEN_HEIGHT).abs() < 0.001);
    assert_eq!(gesture.duration.milliseconds, ScrollEngine::CORRECTION_MILLISECONDS);
}

#[tokio::test]
async fn with_the_keyboard_open_the_finger_starts_above_it() {
    for (mode, flat) in [(Mode::Ios, false), (Mode::Ios, true), (Mode::Android, false)] {
        let list = ScrollingList::new(40, mode).keyboard();
        let list = if flat { list.flat() } else { list };
        let result = run(&list, "Row 15", ScrollDirection::Down, 10).await.unwrap();
        assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
        assert_eq!(list.idle_swipes(), 0);
    }
}

#[tokio::test]
async fn still_covered_after_the_extra_step_covered_with_its_cause() {
    let list = ScrollingList::new(10, Mode::Android).tab_bar();
    // The list cannot move (10 rows fit), so the overshoot changes nothing.
    let error = run(&list, "Row 9", ScrollDirection::Auto, 10).await.unwrap_err();
    assert!(error.code == TrailErrorCode::TargetNotActionable || error.code == TrailErrorCode::TargetNotFound);
}

#[tokio::test]
async fn no_target_one_page_or_the_end_when_the_list_cannot_move() {
    let timeout = ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS;
    let list = ScrollingList::new(40, Mode::Android);
    let request = scroll_request(None, ScrollDirection::Down, ScrollRequest::DEFAULT_MAX_SWIPES, timeout).unwrap();
    let page = run_on(&list, &request, LIST_APP, 10_000_000_000).await.unwrap();
    assert_eq!(page.outcome.swipes, 1);
    assert!(!page.outcome.reached_end);

    let top = ScrollingList::new(40, Mode::Android);
    let request = scroll_request(None, ScrollDirection::Up, ScrollRequest::DEFAULT_MAX_SWIPES, timeout).unwrap();
    let none = run_on(&top, &request, LIST_APP, 10_000_000_000).await.unwrap();
    assert_eq!(none.outcome.swipes, 0);
    assert!(none.outcome.reached_end);
}

#[tokio::test]
async fn ios_a_page_up_at_the_top_moves_nothing_and_is_the_end_not_a_failure() {
    let top = ScrollingList::new(40, Mode::Ios);
    let request = scroll_request(
        None,
        ScrollDirection::Up,
        ScrollRequest::DEFAULT_MAX_SWIPES,
        ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
    )
    .unwrap();
    let result = run_on(&top, &request, LIST_APP, 10_000_000_000).await.unwrap();
    assert!(result.outcome.reached_end);
    assert_eq!(result.outcome.swipes, 1);
    // iOS has no scroll flags: the end is proven by one swipe and a second one through the central
    // band.
    assert_eq!(top.idle_swipes(), 2);
}

#[test]
fn a_target_in_a_section_scrolled_off_the_screen_what_scrolls_is_the_screen_not_the_section() {
    for section_role in [PerceptionRole::Other, PerceptionRole::ScrollView] {
        let section =
            |index: usize, parent: Option<usize>, role: PerceptionRole, label: Option<&str>, y: f64, height: f64| {
                let mut node = node(index, parent, role, "AX", rect(0.0, y, 100.0, height));
                node.label = label.map(str::to_owned);
                node
            };
        let nodes = vec![
            section(0, None, PerceptionRole::Application, None, 0.0, 200.0),
            // The first section of the form, wholly above the screen.
            section(1, Some(0), section_role, None, -150.0, 100.0),
            section(2, Some(1), PerceptionRole::TextField, Some("Birthday"), -150.0, 40.0),
            section(3, Some(1), PerceptionRole::Button, Some("Country"), -100.0, 40.0),
            section(4, Some(0), PerceptionRole::Button, Some("Phone"), 20.0, 40.0),
            section(5, Some(0), PerceptionRole::Button, Some("Continue"), 150.0, 40.0),
        ];
        let snapshot = build(LIST_APP, "sections".to_owned(), 0, nodes);
        let target = snapshot.elements.iter().find(|element| element.label.as_deref() == Some("Birthday")).unwrap();
        let mut state = ScrollRunState::new(
            scroll_request(
                None,
                ScrollDirection::Up,
                ScrollRequest::DEFAULT_MAX_SWIPES,
                ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
            )
            .unwrap(),
        );
        let container = state.container(&snapshot, Some(target)).unwrap();
        assert_eq!(container.map(|container| container.element_id.as_str()), Some("node-0"), "{section_role:?}");
    }
}

#[test]
fn a_scroll_view_the_platform_says_does_not_scroll_is_never_the_container() {
    let mut behind =
        node(1, Some(0), PerceptionRole::ScrollView, "android.widget.ScrollView", rect(0.0, 0.0, 100.0, 200.0));
    // Behind: full screen, a ScrollView role, but Android says it does not scroll.
    behind.scrollable = Some(false);
    // In front: smaller, and the one that scrolls.
    let mut front =
        node(2, Some(0), PerceptionRole::ScrollView, "android.widget.ScrollView", rect(0.0, 20.0, 100.0, 160.0));
    front.scrollable = Some(true);
    front.can_scroll_forward = Some(true);
    front.can_scroll_backward = Some(false);
    let nodes =
        vec![node(0, None, PerceptionRole::Application, "Application", rect(0.0, 0.0, 100.0, 200.0)), behind, front];
    let observation = PlatformPerceptionObservation::new(LIST_APP, geometry(), nodes);
    let request = PerceptionRequest::new(LIST_APP).unwrap();
    let provenance = PerceptionProvenance {
        snapshot_id: "stacked".to_owned(),
        device_id: DeviceId::new(DeviceNamespace::AndroidEmulator, "device").unwrap(),
        session_id: "session".to_owned(),
        generation: 1,
        mutation_sequence: 0,
        captured_at_monotonic_nanoseconds: 1,
    };
    let snapshot = PerceptionSnapshotBuilder::build(observation, &request, provenance).unwrap();
    assert_eq!(ScrollEngine::largest_scrollable(&snapshot).map(|element| element.element_id.as_str()), Some("node-2"));
}

#[test]
fn gesture_inside_the_visible_part_of_the_container_along_the_axis() {
    let viewport = rect(0.0, 0.0, 100.0, 200.0);
    let down =
        ScrollEngine::gesture(&rect(0.0, 100.0, 100.0, 300.0), &viewport, ScrollDirection::Down, 0.6, false).unwrap();
    // Visible part y 100–200: centre 150, ±30.
    assert!((down.from.y - 0.9).abs() < 1e-9);
    assert!((down.to.y - 0.6).abs() < 1e-9);
    assert_eq!(down.from.x, 0.5);
    let right =
        ScrollEngine::gesture(&rect(0.0, 0.0, 100.0, 50.0), &viewport, ScrollDirection::Right, 0.6, false).unwrap();
    assert!(right.from.x > right.to.x);
    assert_eq!(
        ScrollEngine::gesture(&rect(0.0, 300.0, 100.0, 50.0), &viewport, ScrollDirection::Down, 0.6, false),
        None
    );
}

#[tokio::test]
async fn a_paging_carousel_that_flings_past_the_targets_page_turns_back_with_half_the_swipe() {
    let carousel = PagingCarousel::new(4);
    let request = scroll_request(
        Some(actionable("Item 1-0")),
        ScrollDirection::Auto,
        ScrollRequest::DEFAULT_MAX_SWIPES,
        ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
    )
    .unwrap();
    let result = run_on(&carousel, &request, CAROUSEL_APP, 60_000_000_000).await.unwrap();
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
    assert_eq!(carousel.page(), 1);
    let gestures = carousel.gestures();
    // First swipe right (finger left) flung two pages; the turn back moved one, shorter.
    assert_eq!(gestures.len(), 2);
    assert!(gestures[0].from.x > gestures[0].to.x);
    assert!(gestures[1].from.x < gestures[1].to.x);
    assert!((gestures[1].to.x - gestures[1].from.x).abs() < (gestures[0].to.x - gestures[0].from.x).abs());
}

/// A list whose first reads fail, like a screen on its way to another one.
struct InterruptedList {
    list: ScrollingList,
    failures: AtomicUsize,
    error: TrailError,
}

impl InterruptedList {
    fn new(failures: usize, error: TrailError) -> Self {
        Self { list: ScrollingList::new(40, Mode::Android), failures: AtomicUsize::new(failures), error }
    }

    async fn scroll(&self) -> TrailResult<ScrollResult> {
        let request = scroll_request(
            Some(actionable("Row 15")),
            ScrollDirection::Auto,
            ScrollRequest::DEFAULT_MAX_SWIPES,
            ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
        )
        .unwrap();
        run_on(self, &request, LIST_APP, 5_000_000_000).await
    }
}

#[async_trait]
impl ScrollSurface for InterruptedList {
    async fn read(&self) -> TrailResult<Arc<PerceptionSnapshot>> {
        if self.failures.fetch_update(Ordering::SeqCst, Ordering::SeqCst, |left| left.checked_sub(1)).is_ok() {
            return Err(self.error.clone());
        }
        self.list.read().await
    }

    async fn swipe(
        &self,
        gesture: ScrollGesture,
        before: &Arc<PerceptionSnapshot>,
    ) -> TrailResult<Option<Arc<PerceptionSnapshot>>> {
        self.list.swipe(gesture, before).await
    }

    async fn probe_coverage(&self, grounding: GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        self.list.probe_coverage(grounding).await
    }
}

fn unreadable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "The window tree could not be read.")
}

#[tokio::test]
async fn a_screen_in_transition_is_read_again_until_it_can_be() {
    let list = InterruptedList::new(3, unreadable().retryable(true));
    let result = list.scroll().await.unwrap();
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
}

#[tokio::test]
async fn a_screen_never_readable_answers_with_its_own_error_at_the_deadline() {
    let error = InterruptedList::new(usize::MAX, unreadable().retryable(true)).scroll().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn a_read_that_cannot_recover_ends_the_scroll_at_once() {
    let list = InterruptedList::new(2, unreadable());
    assert_eq!(list.scroll().await.unwrap_err().code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(list.failures.load(Ordering::SeqCst), 1);
}

/// A screen being left for another: the first read is still of the old one, further down its list.
struct ArrivingScreen {
    list: ScrollingList,
    reads_before_arrival: AtomicUsize,
}

#[async_trait]
impl ScrollSurface for ArrivingScreen {
    async fn read(&self) -> TrailResult<Arc<PerceptionSnapshot>> {
        if self
            .reads_before_arrival
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |left| left.checked_sub(1))
            .is_err()
        {
            self.list.state.lock().unwrap().offset = 0.0;
        }
        self.list.read().await
    }

    async fn swipe(
        &self,
        gesture: ScrollGesture,
        before: &Arc<PerceptionSnapshot>,
    ) -> TrailResult<Option<Arc<PerceptionSnapshot>>> {
        self.list.swipe(gesture, before).await
    }

    async fn probe_coverage(&self, grounding: GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        self.list.probe_coverage(grounding).await
    }
}

#[tokio::test]
async fn a_scroll_asked_right_after_a_tap_does_not_swipe_past_what_the_new_screen_shows() {
    let screen = ArrivingScreen {
        list: ScrollingList::new(40, Mode::Android).offset(400.0),
        reads_before_arrival: AtomicUsize::new(1),
    };
    let request = scroll_request(
        Some(actionable("Row 2")),
        ScrollDirection::Auto,
        ScrollRequest::DEFAULT_MAX_SWIPES,
        ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
    )
    .unwrap();
    let result = run_on(&screen, &request, LIST_APP, 5_000_000_000).await.unwrap();
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
    assert_eq!(screen.list.gestures(), []);
}
