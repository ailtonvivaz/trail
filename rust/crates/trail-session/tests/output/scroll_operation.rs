//! Scrolling through a Session: each swipe goes through the device's input queue and settles on
//! the Perception the next decision reads.

use std::collections::HashMap;
use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{DeviceNamespace, TrailError, TrailResult};
use trail_device::DeviceDescriptor;
use trail_runtime::{
    ApplicationTarget, ElementInputAction, ElementQuery, ElementQueryFields, ElementWaitCondition, ElementWaitState,
    ElementWaitUntil, InputAction, InputActionRequest, InputCompletionPolicy, InputResolution, InputResolutionMethod,
    PerceptionRole, PlatformActionResult, PlatformElementInputAction, PlatformInputAction, PlatformPerceptionNode,
    PlatformPerceptionObservation, PlatformScreenshot, PlatformVisualObservationSubscription, PlatformVisualSample,
    ScreenStreamEpoch, ScrollDirection, ScrollRequest, ScrollResult, SessionClientKind, SessionOperationKind,
    visual_observation_limits,
};
use trail_session::testing::{
    FakeInputFixture, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage,
};
use trail_session::{DeviceSessionAccess, RuntimeCoordinator};

use crate::output::helpers::{geometry, png_header, rect};
use crate::output::support::{device_id, owner, runtime_with, started_device};

const APPLICATION_ID: &str = "com.example.app";
const ROW_HEIGHT: f64 = 20.0;

const fn milliseconds(value: u64) -> u64 {
    value * 1_000_000
}

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    runtime: Arc<RuntimeCoordinator>,
    clock: Arc<FakeRuntimeClock>,
}

/// A 100×200 pt screen whose list fills it with 30 rows of 20 pt, scrolled down by `offset`.
fn list(offset: f64) -> PlatformPerceptionObservation {
    let geometry = geometry();
    let mut nodes = vec![
        PlatformPerceptionNode::new(
            0,
            None,
            PerceptionRole::Application,
            "Application",
            rect(0.0, 0.0, 100.0, 200.0),
            true,
        ),
        PlatformPerceptionNode::new(1, Some(0), PerceptionRole::List, "List", rect(0.0, 0.0, 100.0, 200.0), true),
    ];
    for row in 0..30 {
        let frame = rect(0.0, row as f64 * ROW_HEIGHT - offset, 100.0, ROW_HEIGHT);
        let mut node = PlatformPerceptionNode::new(nodes.len(), Some(1), PerceptionRole::Button, "Button", frame, true);
        node.label = Some(format!("Row {row}"));
        nodes.push(node);
    }
    PlatformPerceptionObservation::new(APPLICATION_ID, geometry, nodes)
}

/// A screen whose pixels hold still: the settle hears only the Perception.
struct SteadyPixels(PlatformVisualSample);

#[async_trait]
impl PlatformVisualObservationSubscription for SteadyPixels {
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError> {
        Ok(self.0.clone())
    }

    fn cancel(&self) {}
}

fn fixture() -> Fixture {
    fixture_sampling_pixels(true)
}

fn fixture_sampling_pixels(samples_pixels: bool) -> Fixture {
    let device = started_device(&device_id("scroll-device"), "boot-scroll");
    let geometry = geometry();
    let mut output = FakeOutputFixture::new(
        geometry,
        PlatformScreenshot::new(png_header(200, 400), geometry, "a".repeat(64)).unwrap(),
        HashMap::from([(APPLICATION_ID.to_owned(), list(0.0))]),
    );
    let sample = PlatformVisualSample::new(
        ScreenStreamEpoch::new(1).unwrap(),
        1,
        1,
        geometry,
        vec![7; visual_observation_limits::SAMPLE_BYTE_COUNT],
    )
    .unwrap();
    if samples_pixels {
        output.visual_observation_subscription = Some(Arc::new(SteadyPixels(sample)));
    }
    let input = FakeInputFixture::with_operation(|action| {
        let resolution = match action {
            PlatformInputAction::Element(PlatformElementInputAction::Tap { target, .. }) => {
                let mut resolution = InputResolution::new(InputResolutionMethod::NativeElement);
                resolution.target = Some(target.clone());
                resolution
            }
            _ => InputResolution::new(InputResolutionMethod::ExplicitPoint),
        };
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: 0,
            touches: Vec::new(),
        })
    });
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        Some(output),
        Some(input),
        None,
    ));
    let harness = runtime_with(vec![adapter.clone()], 0).unwrap();
    // Before the swipe Row 12 lies below the screen; the swipe carries it to the middle. The
    // screen is read once before it: the swipe settles against the reading it was decided on.
    adapter.set_perception_sequence(vec![list(0.0), list(120.0)], APPLICATION_ID);
    Fixture { device, adapter, runtime: harness.runtime, clock: harness.clock }
}

fn row_query() -> ElementQuery {
    ElementQuery::new(ElementQueryFields { value: Some("Row 12".to_owned()), ..ElementQueryFields::default() }).unwrap()
}

fn inputs(fixture: &Fixture) -> Vec<String> {
    fixture
        .adapter
        .recorded_events()
        .into_iter()
        .filter(|event| event.stage == FakeSessionStage::Input)
        .map(|event| event.detail)
        .collect()
}

/// Runs `operation` on a lease while the clock moves through the swipe's settle: a read right
/// after the swipe sees the change, the polls 100 and 200 ms later see none, and the 300 ms quiet
/// window closes on the third.
async fn settled<T, F, Fut>(fixture: &Fixture, operation: F) -> T
where
    T: Send + 'static,
    F: Fn(DeviceSessionAccess) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = TrailResult<T>> + Send + 'static,
{
    settled_through(fixture, &[100, 200, 300], operation).await
}

/// Runs `operation` on a lease while the clock moves through `wakes`, in milliseconds.
async fn settled_through<T, F, Fut>(fixture: &Fixture, wakes: &[u64], operation: F) -> T
where
    T: Send + 'static,
    F: Fn(DeviceSessionAccess) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = TrailResult<T>> + Send + 'static,
{
    let runtime = fixture.runtime.clone();
    let device_id = fixture.device.device_id.clone();
    let mut task = tokio::spawn(async move {
        let agent = owner(SessionClientKind::Cli, "scroll", "scroll", "c");
        runtime.with_session(&device_id, &agent, SessionOperationKind::Change, operation).await
    });
    for wake in wakes {
        tokio::select! {
            biased;
            // Ended before its settle: its own result says why.
            ended = &mut task => return ended.unwrap().unwrap(),
            () = fixture.clock.advance_to_sleep_until(milliseconds(*wake)) => {}
        }
    }
    let ended = tokio::time::timeout(Duration::from_secs(10), task).await;
    ended.expect("the settle ends on its last quiet read").unwrap().unwrap()
}

async fn scroll_to_the_row(access: DeviceSessionAccess) -> TrailResult<ScrollResult> {
    let request = ScrollRequest::new(
        Some(APPLICATION_ID.to_owned()),
        Some(ElementWaitCondition::new(row_query(), ElementWaitUntil::Actionable, None)?),
        ScrollDirection::Auto,
        None,
        ScrollRequest::DEFAULT_MAX_SWIPES,
        ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
        None,
    )?;
    access.scroll(request).await
}

fn screenshot(offset: u32) -> PlatformScreenshot {
    screenshot_with_footer(offset, None)
}

fn screenshot_with_footer(offset: u32, footer: Option<u8>) -> PlatformScreenshot {
    let image = image::RgbaImage::from_fn(200, 400, |x, y| {
        let fixed = footer.filter(|_| y >= 360);
        let row = (if fixed.is_some() { y } else { y + offset }).to_le_bytes();
        image::Rgba([x as u8 ^ fixed.unwrap_or_default(), row[0], row[1], 255])
    });
    let mut bytes = std::io::Cursor::new(Vec::new());
    image.write_to(&mut bytes, image::ImageFormat::Png).unwrap();
    PlatformScreenshot::new(bytes.into_inner(), geometry(), format!("{offset:064x}")).unwrap()
}

fn page(offset: u32, end: u32, nested: bool) -> PlatformPerceptionObservation {
    let mut observation = list(f64::from(offset) / 2.0);
    let nodes = &mut observation.nodes;
    nodes[1].scrollable = Some(true);
    nodes[1].can_scroll_forward = Some(offset < end);
    nodes[1].can_scroll_backward = Some(offset > 0);
    if nested {
        // The toolbar reaches its limit on the first swipe. The list keeps moving.
        let mut outer = PlatformPerceptionNode::new(
            1,
            Some(0),
            PerceptionRole::ScrollView,
            "ScrollView",
            rect(0.0, 0.0, 100.0, 200.0),
            true,
        );
        outer.scrollable = Some(true);
        outer.can_scroll_forward = Some(offset == 0);
        outer.can_scroll_backward = Some(offset > 0);
        nodes[1].frame_in_screen_points = rect(0.0, 20.0, 100.0, 180.0);
        for node in &mut nodes[1..] {
            node.index += 1;
            node.parent_index = Some(node.parent_index.unwrap() + 1);
        }
        nodes.insert(1, outer);
    }
    observation
}

async fn capture_pages(offsets: &[u32], nested: bool, swipe_ms: u64) -> (u32, &'static str, u32) {
    capture_with_boundaries(offsets, nested, swipe_ms, true).await
}

async fn capture_with_boundaries(
    offsets: &[u32],
    nested: bool,
    swipe_ms: u64,
    reports_boundaries: bool,
) -> (u32, &'static str, u32) {
    let fixture = fixture_sampling_pixels(false);
    let clock = fixture.clock.clone();
    fixture.adapter.set_input_fixture(Some(FakeInputFixture::with_operation(move |_| {
        clock.advance_by(milliseconds(swipe_ms));
        Ok(PlatformActionResult {
            resolution: Some(InputResolution::new(InputResolutionMethod::ExplicitPoint)),
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: milliseconds(swipe_ms),
            touches: Vec::new(),
        })
    })));
    let end = *offsets.iter().max().unwrap();
    let reading = |offset| {
        let mut screen = page(offset, end, nested);
        if !reports_boundaries {
            screen.nodes[1].can_scroll_forward = None;
            screen.nodes[1].can_scroll_backward = None;
        }
        screen
    };
    let polls = if reports_boundaries { 3 } else { 13 };
    let mut reads = vec![reading(offsets[0])];
    for &offset in &offsets[1..] {
        reads.extend(std::iter::repeat_n(reading(offset), polls as usize + 1));
    }
    fixture.adapter.set_perception_sequence(reads, APPLICATION_ID);
    let first = if reports_boundaries { offsets.iter().position(|offset| *offset == 0).unwrap() } else { 0 };
    fixture.adapter.set_screenshot_sequence(offsets[first..].iter().copied().map(screenshot).collect());
    let wakes: Vec<u64> = (1..offsets.len() as u64)
        .flat_map(|swipe| (1..=polls).map(move |poll| swipe * swipe_ms + ((swipe - 1) * polls + poll) * 100))
        .collect();
    let capture = settled_through(&fixture, &wakes, |access| async move {
        let request =
            ScrollRequest::new(Some(APPLICATION_ID.to_owned()), None, ScrollDirection::Down, None, 10, 30_000, None)?;
        let updates = std::sync::Mutex::new(Vec::new());
        let capture = access
            .full_page_with_progress(request, &std::sync::atomic::AtomicBool::new(false), &|pages| {
                updates.lock().unwrap().push(pages);
            })
            .await?;
        assert_eq!(updates.into_inner().unwrap(), (1..=capture.pages).collect::<Vec<_>>());
        Ok(capture)
    })
    .await;
    let height = image::load_from_memory(&capture.png).unwrap().height();
    assert_eq!(capture.geometry.pixel_size.unwrap().height, i64::from(height));
    if capture.pages > 1 {
        assert!(capture.geometry.display.is_none());
        assert!(capture.geometry.corner_radii.is_none());
    }
    assert_eq!(inputs(&fixture).len(), offsets.len() - 1);
    let events = fixture.adapter.recorded_events();
    assert_eq!(
        events.iter().filter(|event| event.stage == FakeSessionStage::Screenshot).count(),
        offsets.len() - first
    );
    fixture.runtime.shutdown().await;
    (capture.pages, capture.stop, height)
}

#[tokio::test]
async fn full_page_samples_the_stream_and_reads_the_tree_once_after_each_swipe() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let fixture = fixture_sampling_pixels(true);
    let mut screen = page(0, 0, false);
    screen.nodes[1].can_scroll_forward = None;
    screen.nodes[1].can_scroll_backward = None;
    fixture.adapter.set_perception_sequence(vec![screen; 3], APPLICATION_ID);
    fixture.adapter.set_screenshot_sequence(vec![screenshot(0); 3]);
    let wakes = (1..=30).map(|n| n * 100).collect::<Vec<_>>();
    let capture = settled_through(&fixture, &wakes, |access| async move {
        let request =
            ScrollRequest::new(Some(APPLICATION_ID.into()), None, ScrollDirection::Down, None, 10, 30_000, None)?;
        access.full_page_screenshot(request, &std::sync::atomic::AtomicBool::new(false)).await
    })
    .await;
    let events = fixture.adapter.recorded_events();
    let count = |stage| events.iter().filter(|event| event.stage == stage).count();
    assert_eq!((capture.pages, capture.stop), (1, "end"));
    assert_eq!(count(FakeSessionStage::Input), 2);
    assert_eq!(count(FakeSessionStage::Visual), 2);
    assert_eq!(count(FakeSessionStage::Perception), 3);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn full_page_ignores_a_collapsing_bar_below_an_unchanged_list() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let fixture = fixture_sampling_pixels(false);
    let screen = |inset: f64| {
        let mut screen = list(0.0);
        screen.nodes[1].frame_in_screen_points = rect(0.0, 0.0, 100.0, 180.0);
        screen.nodes.push(PlatformPerceptionNode::new(
            screen.nodes.len(),
            Some(1),
            PerceptionRole::Other,
            "AXGroup",
            rect(0.0, 180.0 - inset, 100.0, inset),
            true,
        ));
        screen
    };
    let mut reads = vec![screen(10.0)];
    reads.extend(std::iter::repeat_n(screen(7.0), 14));
    reads.extend(std::iter::repeat_n(screen(10.0), 14));
    fixture.adapter.set_perception_sequence(reads, APPLICATION_ID);
    fixture.adapter.set_screenshot_sequence(vec![screenshot(0), screenshot_with_footer(0, Some(255)), screenshot(0)]);
    let wakes = (1..=26).map(|n| n * 100).collect::<Vec<_>>();
    let capture = settled_through(&fixture, &wakes, |access| async move {
        let request =
            ScrollRequest::new(Some(APPLICATION_ID.into()), None, ScrollDirection::Down, None, 10, 30_000, None)?;
        access.full_page_screenshot(request, &std::sync::atomic::AtomicBool::new(false)).await
    })
    .await;
    assert_eq!((capture.pages, capture.stop), (1, "end"));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn full_page_does_not_pull_down_a_sheet_by_swiping_its_background() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let fixture = fixture_sampling_pixels(false);
    let mut screen = list(0.0);
    screen.nodes.truncate(4);
    screen.nodes[1].role = PerceptionRole::Other;
    screen.nodes[2].role = PerceptionRole::Other;
    screen.nodes[2].accessibility_identifier = Some("PopoverDismissRegion".into());
    screen.nodes[2].frame_in_screen_points = rect(-100.0, -200.0, 300.0, 600.0);
    fixture.adapter.set_perception_sequence(vec![screen], APPLICATION_ID);
    fixture.adapter.set_screenshot_sequence(vec![screenshot(0), screenshot(0)]);
    let wakes = (1..=26).map(|n| n * 100).collect::<Vec<_>>();
    let capture = settled_through(&fixture, &wakes, |access| async move {
        let request =
            ScrollRequest::new(Some(APPLICATION_ID.into()), None, ScrollDirection::Down, None, 1, 30_000, None)?;
        access.full_page_screenshot(request, &std::sync::atomic::AtomicBool::new(false)).await
    })
    .await;
    assert_eq!(inputs(&fixture), Vec::<String>::new());
    assert_eq!((capture.pages, capture.stop), (1, "end"));
    assert_eq!(capture.viewport.height, 400);
    assert_eq!((capture.viewport.fixed_top_height, capture.viewport.fixed_bottom_height), (None, None));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn full_page_uses_stable_controls_to_disambiguate_repeated_form_sections() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let fixture = fixture_sampling_pixels(false);
    let screen = |offset| {
        let mut screen = page(offset, 220, false);
        for node in &mut screen.nodes[2..] {
            node.accessibility_identifier = Some(format!("field.{}", node.index));
        }
        screen
    };
    let pixels = |offset: u32| {
        // Each section repeats after 160 pixels. Both 60 and 220 look identical.
        let image =
            image::RgbaImage::from_fn(200, 400, |x, y| image::Rgba([x as u8, ((y + offset) % 160) as u8, 0, 255]));
        let mut bytes = std::io::Cursor::new(Vec::new());
        image.write_to(&mut bytes, image::ImageFormat::Png).unwrap();
        PlatformScreenshot::new(bytes.into_inner(), geometry(), format!("{offset:064x}")).unwrap()
    };
    let mut reads = vec![screen(0)];
    reads.extend(std::iter::repeat_n(screen(220), 4));
    fixture.adapter.set_perception_sequence(reads, APPLICATION_ID);
    fixture.adapter.set_screenshot_sequence(vec![pixels(0), pixels(220)]);
    let capture = settled_through(&fixture, &[100, 200, 300], |access| async move {
        let request =
            ScrollRequest::new(Some(APPLICATION_ID.into()), None, ScrollDirection::Down, None, 10, 30_000, None)?;
        access.full_page_screenshot(request, &std::sync::atomic::AtomicBool::new(false)).await
    })
    .await;
    assert_eq!((capture.pages, capture.stop), (2, "end"));
    assert_eq!(image::load_from_memory(&capture.png).unwrap().height(), 620);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_partial_page_pins_only_the_verified_area_outside_the_list() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let fixture = fixture_sampling_pixels(false);
    let screen = |offset| {
        let mut screen = page(offset, 300, false);
        screen.nodes[1].frame_in_screen_points = rect(0.0, 20.0, 100.0, 160.0);
        screen
    };
    let mut reads = vec![screen(0)];
    reads.extend(std::iter::repeat_n(screen(120), 4));
    fixture.adapter.set_perception_sequence(reads, APPLICATION_ID);
    // The area above the list repaints while the footer stays in place.
    fixture
        .adapter
        .set_screenshot_sequence(vec![screenshot_with_footer(0, Some(0)), screenshot_with_footer(120, Some(0))]);
    let capture = settled(&fixture, |access| async move {
        let request =
            ScrollRequest::new(Some(APPLICATION_ID.into()), None, ScrollDirection::Down, None, 2, 30_000, None)?;
        access.full_page_screenshot(request, &std::sync::atomic::AtomicBool::new(false)).await
    })
    .await;
    assert_eq!((capture.pages, capture.stop), (2, "maxPages"));
    assert_eq!(capture.geometry.pixel_size.unwrap().height, 520);
    assert_eq!(
        capture.viewport,
        trail_session::PageViewport { height: 400, fixed_top_height: None, fixed_bottom_height: Some(40) }
    );
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn full_page_rejects_a_missed_drag_while_the_list_can_still_scroll() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let fixture = fixture_sampling_pixels(false);
    fixture.adapter.set_perception_sequence(vec![page(0, 220, false); 15], APPLICATION_ID);
    fixture.adapter.set_screenshot_sequence(vec![screenshot(0); 2]);
    // An unchanged list waits through the full no-change window.
    let wakes = (1..=13).map(|n| n * 100).collect::<Vec<_>>();
    let error = settled_through(&fixture, &wakes, |access| async move {
        let request =
            ScrollRequest::new(Some(APPLICATION_ID.into()), None, ScrollDirection::Down, None, 10, 30_000, None)?;
        Ok(access.full_page_screenshot(request, &std::sync::atomic::AtomicBool::new(false)).await.unwrap_err())
    })
    .await;
    assert_eq!(error.code, trail_base::TrailErrorCode::ObservationStale);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn full_page_stops_at_the_visual_boundary_without_an_extra_swipe() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let offsets = [0, 0, 120, 240, 360, 480, 480];
    assert_eq!(capture_with_boundaries(&offsets, false, 0, false).await, (5, "end", 880));
}

#[tokio::test]
async fn full_page_continues_inside_a_collapsed_toolbar() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    assert_eq!(capture_pages(&[0, 100, 200], true, 0).await, (3, "end", 600));
}

#[tokio::test]
async fn full_page_stops_after_the_last_page_without_swiping_back() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let offsets = [0, 120, 240, 360, 480, 600, 720];
    assert_eq!(capture_pages(&offsets, false, 0).await, (7, "end", 1120));
}

#[tokio::test]
async fn full_page_from_the_middle_includes_the_top_and_leaves_the_list_at_the_end() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let offsets = [240, 120, 0, 120, 240, 360, 480, 600, 720];
    assert_eq!(capture_pages(&offsets, false, 1500).await, (7, "end", 1120));
}

#[tokio::test]
async fn a_scroll_settles_on_the_tree_alone_where_the_platform_samples_no_pixels() {
    let fixture = fixture_sampling_pixels(false);
    let result = settled(&fixture, scroll_to_the_row).await;

    assert_eq!(result.outcome.swipes, 1);
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
    assert_eq!(inputs(&fixture), vec!["physical:swipe+pastScreenReader".to_owned()]);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_list_that_bounces_at_its_end_and_comes_back_has_ended() {
    let fixture = fixture_sampling_pixels(false);
    // Each of the two swipes that prove the end is read once as the list bounces, 100 ms before it
    // is back where it was.
    let (end, bounce) = (list(400.0), list(430.0));
    let swipe = [bounce, end.clone(), end.clone(), end.clone(), end.clone()];
    fixture.adapter.set_perception_sequence([vec![end], swipe.to_vec(), swipe.to_vec()].concat(), APPLICATION_ID);

    let result = settled_through(&fixture, &[100, 200, 300, 400, 500, 600, 700, 800], |access| async move {
        let page = ScrollRequest::new(
            Some(APPLICATION_ID.to_owned()),
            None,
            ScrollDirection::Down,
            None,
            ScrollRequest::DEFAULT_MAX_SWIPES,
            ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
            None,
        )?;
        access.scroll(page).await
    })
    .await;

    assert!(result.outcome.reached_end);
    assert_eq!(inputs(&fixture).len(), 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_scroll_swipes_inside_the_list_through_the_devices_input_queue_until_the_element_is_actionable() {
    let fixture = fixture();
    let result = settled(&fixture, scroll_to_the_row).await;

    assert_eq!(result.application_id, APPLICATION_ID);
    assert_eq!(result.outcome.swipes, 1);
    assert_eq!(result.outcome.direction, ScrollDirection::Down);
    assert_eq!(result.outcome.container_id.as_deref(), Some("node-1"));
    assert!(!result.outcome.reached_end);
    assert_eq!(result.element.map(|element| element.state), Some(ElementWaitState::Actionable));
    // The swipe is the device's own input, marked to go past a screen reader.
    assert_eq!(inputs(&fixture), vec!["physical:swipe+pastScreenReader".to_owned()]);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_element_action_with_scroll_into_view_scrolls_first_and_reports_the_scroll_in_its_receipt() {
    let fixture = fixture();
    let receipt = settled(&fixture, |access| async move {
        let tap = InputActionRequest::new(
            "00000000-0000-0000-0000-000000000001",
            InputAction::Element(Box::new(ElementInputAction::Tap {
                application: ApplicationTarget::identifier(APPLICATION_ID)?,
                query: row_query(),
            })),
            InputCompletionPolicy::dispatch(),
            true,
            None,
            false,
        )?;
        access.perform_input(tap).await
    })
    .await;

    let scroll = receipt.scroll.expect("The receipt reports the scroll before the tap");
    assert_eq!(scroll.swipes, 1);
    assert_eq!(scroll.direction, ScrollDirection::Down);
    assert_eq!(inputs(&fixture), vec!["physical:swipe+pastScreenReader".to_owned(), "element:tap".to_owned()]);
    let target = receipt.resolution.and_then(|resolution| resolution.target).unwrap();
    assert_eq!(target.label.as_deref(), Some("Row 12"));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn an_element_action_without_scroll_into_view_does_not_scroll() {
    let fixture = fixture();
    let agent = owner(SessionClientKind::Cli, "scroll", "scroll", "c");
    let receipt = fixture
        .runtime
        .with_session(&fixture.device.device_id, &agent, SessionOperationKind::Change, |access| async move {
            let tap = InputActionRequest::new(
                "00000000-0000-0000-0000-000000000002",
                InputAction::Element(Box::new(ElementInputAction::Tap {
                    application: ApplicationTarget::identifier(APPLICATION_ID)?,
                    query: row_query(),
                })),
                InputCompletionPolicy::dispatch(),
                false,
                None,
                false,
            )?;
            access.perform_input(tap).await
        })
        .await
        .unwrap();
    assert_eq!(receipt.scroll, None);
    // The platform resolves the row on its own surface; nothing swiped before the tap.
    assert_eq!(inputs(&fixture), vec!["element:tap".to_owned()]);
    fixture.runtime.shutdown().await;
}
