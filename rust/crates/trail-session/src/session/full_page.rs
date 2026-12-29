//! Vertical screenshots use the same focused application, settled swipes and target as scroll.

mod indicator;
mod overlap;
mod stroke;
mod viewport;

pub use viewport::PageViewport;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use image::RgbaImage;
use trail_base::{TrailError, TrailErrorCode, TrailResult, runtime_deadline};
use trail_runtime::{
    InputDuration, LiveScreenFrameConnection, PagePanConnection, PerceptionElement, PerceptionSnapshot,
    ScreenReaderTouch, ScrollDirection, ScrollEngine, ScrollGesture, ScrollRequest, ScrollRunState, ScrollSurface,
};

use super::session_handle::DeviceSessionAccess;
use overlap::Frame;
use stroke::Stroke;

/// The combined image and its stopping condition.
#[derive(Debug)]
pub struct FullPageScreenshot {
    pub png: Vec<u8>,
    pub geometry: trail_runtime::ScreenGeometry,
    pub viewport: PageViewport,
    pub pages: u32,
    pub stop: &'static str,
}

impl DeviceSessionAccess {
    /// Capture one vertical list while holding this lease. Leave the list where capture stops.
    pub async fn full_page_screenshot(
        &self,
        request: ScrollRequest,
        cancelled: &AtomicBool,
    ) -> TrailResult<FullPageScreenshot> {
        self.full_page_with_progress(request, cancelled, &|_| {}).await
    }

    pub async fn full_page_with_progress(
        &self,
        request: ScrollRequest,
        cancelled: &AtomicBool,
        progress: &(dyn Fn(u32) + Send + Sync),
    ) -> TrailResult<FullPageScreenshot> {
        let clock = self.runtime_clock();
        let deadline = runtime_deadline(request.timeout_nanoseconds(), clock.as_ref());
        let reader = self.screen_reader_for_action(request.expect_screen_reader).await?;
        let focus = self.operation_focus(request.application_id.as_deref(), false).await?;
        let mut surface = self.scroll_surface(&request, &focus)?;
        let mut snapshot = surface.read().await?;
        let named = request.within.is_some();
        let maximum = request.max_swipes;
        let capture_timeout = request.timeout_milliseconds;
        let mut state = ScrollRunState::new(request);
        let target = state.container(&snapshot, None)?.filter(|container| {
            // A sheet's dismissal region extends past every edge of the viewport. Its
            // parent is not a list. Pulling down on that backdrop dismisses the sheet.
            ScrollEngine::is_scrollable(container)
                || !snapshot.elements.iter().any(|child| {
                    let frame = child.frame_in_screen_points;
                    let viewport = snapshot.geometry.viewport_in_screen_points;
                    child.parent_element_id.as_deref() == Some(&container.element_id)
                        && child.accessibility_identifier.as_deref() == Some("PopoverDismissRegion")
                        && frame.width > viewport.width
                        && frame.height > viewport.height
                })
        });
        if named
            && target.is_none_or(|element| {
                !ScrollEngine::is_scrollable(element) && !ScrollEngine::is_overflowing(element, &snapshot, true)
            })
        {
            return Err(missing());
        }
        if cancelled.load(Ordering::Acquire) {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "Full-page screenshot cancelled."));
        }
        let Some(target) = target else {
            let capture = self.capture_screenshot().await?;
            focus.confirm().await?;
            progress(1);
            let height = trail_runtime::png_pixel_size(&capture.png)?.height;
            return Ok(FullPageScreenshot {
                geometry: capture.geometry,
                png: capture.png,
                viewport: PageViewport::single(u32::try_from(height).map_err(|_| unreliable())?),
                pages: 1,
                stop: "end",
            });
        };
        // Without directional flags we must probe both edges with a swipe and
        // distinguish elastic motion from a change to the visible rows.
        if target.can_scroll_forward.is_none() && target.can_scroll_backward.is_none() {
            surface.settle_for_capture(capture_timeout);
        }

        // When the list reports its top, a fling can cross any number of rows.
        // No pixels from the trip up will be used in the output.
        for attempt in 0..=ScrollRequest::MAXIMUM_SWIPES {
            let container = state.container_for_direction(&snapshot, ScrollDirection::Up).ok_or_else(missing)?;
            if container.can_scroll_backward != Some(true) {
                break;
            }
            if attempt == ScrollRequest::MAXIMUM_SWIPES || clock.now() >= deadline {
                return Err(top_timeout());
            }
            if cancelled.load(Ordering::Acquire) {
                return Err(TrailError::new(TrailErrorCode::Cancelled, "Full-page screenshot cancelled."));
            }
            let gesture = page_gesture(container, &snapshot, ScrollDirection::Up, 0.78, 65)?;
            snapshot = match surface.swipe(gesture, &snapshot).await? {
                Some(settled) => settled,
                None => surface.read().await?,
            };
        }
        let capture = self.capture_screenshot().await?;
        focus.confirm().await?;
        let live = self.offers_platform_connection::<dyn LiveScreenFrameConnection>()?;
        let pan = !live
            && !ScreenReaderTouch::reaches_reader(reader.as_ref())
            && self.offers_platform_connection::<dyn PagePanConnection>()?
            && self
                .with_platform_connection::<dyn PagePanConnection, _, _, _>(|connection| async move {
                    Ok(connection.available())
                })
                .await?;
        let mut run = Run {
            access: self,
            surface: &surface,
            focus: &focus,
            state,
            snapshot,
            frame: Arc::new(Frame::decode(&capture.png)?),
            live,
            pan,
            deadline,
            cancelled,
        };
        let Collected { pages, stop, output, viewport: page_viewport } = run.collect(maximum, progress).await?;
        run.limit()?;
        let mut geometry = capture.geometry;
        let png = if let Some(output) = output {
            // A page has its own pixel extent, independent of the device's native panel.
            let mut viewport = geometry.viewport_in_screen_points;
            viewport.height = f64::from(output.height()) / geometry.scale;
            geometry = trail_runtime::ScreenGeometry::new(
                viewport,
                Some(trail_runtime::ScreenPixelSize::new(output.width().into(), output.height().into())?),
                geometry.scale,
                geometry.device_physical_orientation,
                None,
                None,
            )?;
            tokio::task::spawn_blocking(move || page_viewport.encode(&output))
                .await
                .map_err(|_| TrailError::new(TrailErrorCode::Internal, "PNG encoder stopped."))??
        } else {
            capture.png
        };
        Ok(FullPageScreenshot { geometry, png, pages, stop, viewport: page_viewport })
    }
}

fn top_timeout() -> TrailError {
    TrailError::new(TrailErrorCode::Timeout, "Couldn’t reach the top. Start closer to the beginning of the list.")
}

fn page_gesture(
    container: &PerceptionElement,
    snapshot: &PerceptionSnapshot,
    direction: ScrollDirection,
    fraction: f64,
    duration: u64,
) -> TrailResult<ScrollGesture> {
    let mut gesture = ScrollEngine::gesture(
        &ScrollEngine::frame_above_keyboard(container, snapshot),
        &snapshot.geometry.viewport_in_screen_points,
        direction,
        fraction,
        false,
    )
    .ok_or_else(missing)?;
    gesture.duration = InputDuration::new(duration)?;
    Ok(gesture)
}

fn missing() -> TrailError {
    TrailError::new(TrailErrorCode::ScrollContainerNotFound, "The scroll container is missing or off screen.")
}

fn unreliable() -> TrailError {
    TrailError::new(
        TrailErrorCode::ObservationStale,
        "Couldn’t match overlapping rows reliably. Wait for the content to stop changing or choose another scroll container.",
    )
    .detail("reason", "full_page_overlap")
}

struct Collected {
    pages: u32,
    stop: &'static str,
    output: Option<RgbaImage>,
    viewport: PageViewport,
}

struct Run<'a> {
    access: &'a DeviceSessionAccess,
    surface: &'a dyn ScrollSurface,
    focus: &'a super::application_focus::ApplicationFocus,
    state: ScrollRunState,
    snapshot: Arc<PerceptionSnapshot>,
    frame: Arc<Frame>,
    live: bool,
    pan: bool,
    deadline: u64,
    cancelled: &'a AtomicBool,
}

impl Run<'_> {
    fn container(&self) -> TrailResult<&PerceptionElement> {
        self.state.resolved_container(&self.snapshot).ok_or_else(missing)
    }

    fn can_move(&mut self, direction: ScrollDirection) -> TrailResult<bool> {
        let container = self.state.container_for_direction(&self.snapshot, direction).ok_or_else(missing)?;
        Ok(ScrollEngine::can_move(container, direction))
    }

    fn limit(&self) -> TrailResult<Option<&'static str>> {
        if self.cancelled.load(Ordering::Acquire) {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "Full-page screenshot cancelled."));
        }
        Ok((self.access.runtime_clock().now() >= self.deadline).then_some("timeout"))
    }

    async fn collect(&mut self, maximum: u32, progress: &(dyn Fn(u32) + Send + Sync)) -> TrailResult<Collected> {
        // Never label a middle page as the top of a long feed.
        let reference = self.frame.clone();
        let mut climbed = false;
        for attempt in 0..=ScrollRequest::MAXIMUM_SWIPES {
            if !self.can_move(ScrollDirection::Up)? {
                break;
            }
            if self.limit()?.is_some() || attempt == ScrollRequest::MAXIMUM_SWIPES {
                return Err(top_timeout());
            }
            if !self.climb().await? {
                break;
            }
            climbed = true;
        }
        let first = self.frame.clone();
        let mut viewport = PageViewport::candidates(first.image.height(), self.visible_rows()?);
        let mut output = self.frame.image.clone();
        let mut pages = 1;
        progress(pages);
        let stop = 'capture: loop {
            if let Some(limit) = self.limit()? {
                break limit;
            }
            if !self.can_move(ScrollDirection::Down)? {
                break "end";
            }
            if pages >= maximum {
                break "maxPages";
            }
            let stroke = self.advance(self.live && maximum - pages > 1).await?;
            if stroke.is_empty() {
                break self.limit()?.unwrap_or("end");
            }
            if self.live && pages == 1 {
                indicator::clear_indicator(&mut output, &self.frame.image);
                indicator::clear_indicator(&mut output, &reference.image);
            }
            for (motion, mut frame) in stroke.frames {
                if pages >= maximum {
                    break 'capture "maxPages";
                }
                if self.live {
                    let image = &mut Arc::make_mut(&mut frame).image;
                    indicator::clear_indicator(image, &reference.image);
                    indicator::clear_indicator(image, &self.frame.image);
                }
                if !motion.append(&mut output, &frame.image) {
                    break 'capture "size";
                }
                viewport.verify(&first, &frame, self.visible_rows()?);
                pages += 1;
                progress(pages);
            }
        };
        if pages == 1 {
            viewport = PageViewport::single(first.image.height());
        }
        Ok(Collected { pages, stop, output: (pages > 1 || climbed).then_some(output), viewport })
    }

    async fn swipe(&mut self, direction: ScrollDirection, continuous: bool) -> TrailResult<Stroke> {
        let container = self.container()?;
        if self.pan
            && direction == ScrollDirection::Down
            && container.can_scroll_forward.is_some()
            && container.can_scroll_backward.is_some()
        {
            let gesture = page_gesture(container, &self.snapshot, direction, 0.70, 96)?;
            self.focus.confirm().await?;
            let access = self.access;
            access
                .with_platform_connection::<dyn PagePanConnection, _, _, _>(|connection| async move {
                    access
                        .perform_ordered_mutation(
                            "input.scroll",
                            true,
                            move || async move { connection.pan(gesture).await },
                        )
                        .await
                })
                .await?;
            self.snapshot = self.surface.read().await?;
            return Ok(Stroke::default());
        }
        let (fraction, duration) = if continuous {
            (0.58, 165)
        } else if self.live && direction == ScrollDirection::Up {
            (0.34, 145)
        } else if container.can_scroll_forward.is_some() && container.can_scroll_backward.is_some() {
            // A bounded list reports both edges. Cover more of its visible area
            // per gesture, leaving room for momentum and a verified overlap.
            (0.57, 620)
        } else {
            (0.4, ScrollEngine::SWIPE_MILLISECONDS)
        };
        let gesture = page_gesture(container, &self.snapshot, direction, fraction, duration)?;
        let mut stroke = Stroke::default();
        let settled = {
            let mut swipe = self.surface.swipe(gesture, &self.snapshot);
            if continuous {
                tokio::select! {
                    biased;
                    result = &mut swipe => result?,
                    sampled = stroke.sample(self) => {
                        // Even a failed sample must not abandon the in-flight gesture.
                        let settled = swipe.await?;
                        sampled?;
                        settled
                    }
                }
            } else {
                swipe.await?
            }
        };
        self.snapshot = match settled {
            Some(settled) => settled,
            None => self.surface.read().await?,
        };
        Ok(stroke)
    }

    fn visible_rows(&self) -> TrailResult<std::ops::Range<usize>> {
        let frame = self.container()?.frame_in_screen_points;
        let viewport = self.snapshot.geometry.viewport_in_screen_points;
        let height = f64::from(self.frame.image.height());
        let row = |y: f64| ((y - viewport.y) / viewport.height * height).round().clamp(0.0, height) as usize;
        Ok(row(frame.y)..row(frame.y + frame.height))
    }

    async fn read_after_swipe(&self) -> TrailResult<Arc<Frame>> {
        let next = if self.live {
            self.live_frame().await?
        } else {
            Frame::decode(&self.access.capture_screenshot().await?.png)?
        };
        self.focus.confirm().await?;
        Ok(Arc::new(next))
    }

    fn stationary(&self, next: &Frame, rows: std::ops::Range<usize>, before: &[String]) -> TrailResult<bool> {
        // Only discount changes outside the list when its bounds are unchanged.
        if (rows == self.visible_rows()? && self.frame.matches_in(next, rows)) || self.frame.matches(next) {
            // Identical pixels with different elements can be two copies of a recycled row.
            if before != ScrollEngine::content_signature(self.container()?, &self.snapshot) {
                return Err(unreliable());
            }
            return Ok(true);
        }
        Ok(false)
    }

    async fn climb(&mut self) -> TrailResult<bool> {
        let before = ScrollEngine::content_signature(self.container()?, &self.snapshot);
        let rows = self.visible_rows()?;
        self.swipe(ScrollDirection::Up, false).await?;
        let next = self.read_after_swipe().await?;
        if self.stationary(&next, rows, &before)? {
            return Ok(false);
        }
        // No image is kept on the way up. The return to rest at the top, rather
        // than an overlap on a fast upward swipe, establishes the first frame.
        self.frame = next;
        Ok(true)
    }

    async fn advance(&mut self, continuous: bool) -> TrailResult<Stroke> {
        let before = ScrollEngine::content_signature(self.container()?, &self.snapshot);
        let rows = self.visible_rows()?;
        let previous = self.snapshot.clone();
        let mut stroke = self.swipe(ScrollDirection::Down, continuous).await?;
        let mut next = self.read_after_swipe().await?;
        if self.pan && self.container()?.can_scroll_forward == Some(false) {
            // A short final page can stretch under the finger. At the edge only,
            // wait for the rebound to finish before verifying the last seam.
            let clock = self.access.runtime_clock();
            let until = runtime_deadline(900_000_000, clock.as_ref());
            loop {
                clock.sleep_until(runtime_deadline(45_000_000, clock.as_ref())).await;
                let later = self.read_after_swipe().await?;
                if next.matches_in(&later, self.visible_rows()?) {
                    next = later;
                    break;
                }
                if self.limit()?.is_some() {
                    return Ok(Stroke::default());
                }
                if clock.now() >= until {
                    return Err(unreliable());
                }
                next = later;
            }
        }
        if self.stationary(&next, rows, &before)? {
            // An ignored drag is not proof of an edge when the list reports more rows.
            if self.container()?.can_scroll_forward == Some(true) {
                return Err(unreliable());
            }
            return Ok(Stroke::default());
        }
        // Repeated forms can match a different section more often than their actual
        // overlap. Use stable, independently moving labels to disambiguate settled
        // frames, and still require the pixels to prove the entire seam.
        if !self.live
            && let Some(distance) = anchored_distance(&previous, &self.snapshot)
        {
            let motion = self.frame.overlap_at(&next, Some(distance)).ok_or_else(unreliable)?;
            stroke.frames.push((motion, next.clone()));
        } else {
            stroke.finish(&self.frame, next.clone())?;
        }
        self.frame = next;
        Ok(stroke)
    }
}

fn anchored_distance(before: &PerceptionSnapshot, after: &PerceptionSnapshot) -> Option<usize> {
    fn unique(snapshot: &PerceptionSnapshot) -> std::collections::HashMap<&str, Option<trail_runtime::ScreenRect>> {
        let mut positions = std::collections::HashMap::new();
        for element in &snapshot.elements {
            if let Some(id) = element.accessibility_identifier.as_deref().filter(|id| !id.is_empty()) {
                positions.entry(id).and_modify(|r| *r = None).or_insert(Some(element.frame_in_screen_points));
            }
        }
        positions
    }
    let old = unique(before);
    let mut shifts = Vec::new();
    for (id, new) in unique(after) {
        let (Some(Some(a)), Some(b)) = (old.get(id), new) else { continue };
        if a.x != b.x || a.width != b.width || (a.height - b.height).abs() > 0.1 || a.is_empty() {
            continue;
        }
        let distance = ((a.y - b.y) * before.geometry.scale).round();
        if distance > 1.0 {
            shifts.push((distance as usize, b.y));
        }
    }
    shifts.sort_unstable_by_key(|(distance, _)| *distance);
    let distance = shifts.get(shifts.len() / 2)?.0;
    let mut top = f64::INFINITY;
    let mut bottom = f64::NEG_INFINITY;
    for (other, y) in shifts {
        if other.abs_diff(distance) > 1 {
            return None;
        }
        top = top.min(y);
        bottom = bottom.max(y);
    }
    (bottom - top > 12.0).then_some(distance)
}
