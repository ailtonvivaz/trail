//! Vertical screenshots use the same focused application, settled swipes and target as scroll.

mod overlap;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use image::{ImageEncoder, RgbaImage, codecs::png::PngEncoder};
use trail_base::{TrailError, TrailErrorCode, TrailResult, runtime_deadline};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    PerceptionElement, PerceptionSnapshot, ScrollDirection, ScrollEngine, ScrollRequest, ScrollRunState, ScrollSurface,
};

use super::session_handle::DeviceSessionAccess;
use overlap::{Frame, Motion};

static LOG: Logger = Logger::new(Area::Runtime, "full_page");

/// The combined image and its stopping condition.
#[derive(Debug)]
pub struct FullPageScreenshot {
    pub png: Vec<u8>,
    pub pages: u32,
    pub stop: &'static str,
    pub restored: bool,
}

impl DeviceSessionAccess {
    /// Capture one vertical list while holding this lease, including restoration.
    pub async fn full_page_screenshot(
        &self,
        request: ScrollRequest,
        cancelled: &AtomicBool,
    ) -> TrailResult<FullPageScreenshot> {
        let clock = self.runtime_clock();
        let deadline = runtime_deadline(request.timeout_nanoseconds(), clock.as_ref());
        self.screen_reader_for_action(request.expect_screen_reader).await?;
        let focus = self.operation_focus(request.application_id.as_deref(), false).await?;
        let mut surface = self.scroll_surface(&request, &focus)?;
        let snapshot = surface.read().await?;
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
        let capture = self.capture_screenshot().await?;
        focus.confirm().await?;
        let Some(target) = target else {
            return Ok(FullPageScreenshot { png: capture.png, pages: 1, stop: "end", restored: true });
        };
        // Without directional flags we must probe both edges with a swipe. Let the
        // indicator fade before keeping those frames or comparing them for a bounce.
        if target.can_scroll_forward.is_none() && target.can_scroll_backward.is_none() {
            surface.wait_for_indicator_fade(capture_timeout);
        }

        let original = Arc::new(Frame::decode(&capture.png)?);
        let signature = ScrollEngine::content_signature(target, &snapshot);
        let mut run = Run {
            access: self,
            surface: &surface,
            focus: &focus,
            state,
            snapshot,
            frame: original.clone(),
            started_at_top: false,
            position: 0,
            measured: true,
            deadline,
            cancelled,
        };
        let started = clock.now();
        let result = run.collect(maximum).await;
        let elapsed = clock.now().saturating_sub(started);
        let restored = match run.restore(&original, &signature, elapsed).await {
            Ok(restored) => restored,
            Err(error) => {
                LOG.debug("full_page_restore_failed", &[("error", LogValue::error(&error))]);
                false
            }
        };
        run.limit()?;
        let (pages, stop, output) = result.map_err(|error| error.detail("positionRestored", restored.to_string()))?;
        let png = if let Some(output) = output {
            tokio::task::spawn_blocking(move || {
                let mut bytes = Vec::new();
                PngEncoder::new(&mut bytes)
                    .write_image(&output, output.width(), output.height(), image::ExtendedColorType::Rgba8)
                    .map_err(|_| TrailError::new(TrailErrorCode::Internal, "Couldn’t encode the full-page PNG."))?;
                Ok::<_, TrailError>(bytes)
            })
            .await
            .map_err(|_| TrailError::new(TrailErrorCode::Internal, "PNG encoder stopped."))??
        } else {
            capture.png
        };
        Ok(FullPageScreenshot { png, pages, stop, restored })
    }
}

fn missing() -> TrailError {
    TrailError::new(TrailErrorCode::ScrollContainerNotFound, "The scroll container is missing or off screen.")
}

fn unreliable() -> TrailError {
    TrailError::new(
        TrailErrorCode::ObservationStale,
        "Couldn’t match overlapping rows reliably. Wait for the content to stop changing or choose another scroll container.",
    )
}

struct Run<'a> {
    access: &'a DeviceSessionAccess,
    surface: &'a dyn ScrollSurface,
    focus: &'a super::application_focus::ApplicationFocus,
    state: ScrollRunState,
    snapshot: Arc<PerceptionSnapshot>,
    frame: Arc<Frame>,
    started_at_top: bool,
    // Distance in native pixels from the initial viewport, including the climb to the top.
    position: i64,
    measured: bool,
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

    async fn collect(&mut self, maximum: u32) -> TrailResult<(u32, &'static str, Option<RgbaImage>)> {
        // Never label a middle page as the top of a long feed.
        for attempt in 0..=ScrollRequest::MAXIMUM_SWIPES {
            if !self.can_move(ScrollDirection::Up)? {
                break;
            }
            if self.limit()?.is_some() || attempt == ScrollRequest::MAXIMUM_SWIPES {
                return Err(TrailError::new(
                    TrailErrorCode::Timeout,
                    "Couldn’t reach the top. Start closer to the beginning of the list.",
                ));
            }
            if self.step(ScrollDirection::Up, 0.4).await?.is_none() {
                break;
            }
        }
        self.started_at_top = self.position == 0;
        let mut output = self.frame.image.clone();
        let mut pages = 1;
        let stop = loop {
            if let Some(limit) = self.limit()? {
                break limit;
            }
            if !self.can_move(ScrollDirection::Down)? {
                break "end";
            }
            if pages >= maximum {
                break "maxPages";
            }
            let Some(motion) = self.step(ScrollDirection::Down, 0.4).await? else { break "end" };
            if !motion.append(&mut output, &self.frame.image) {
                break "size";
            }
            pages += 1;
        };
        Ok((pages, stop, (pages > 1 || !self.started_at_top).then_some(output)))
    }

    async fn swipe(&mut self, direction: ScrollDirection, fraction: f64) -> TrailResult<()> {
        let container = self.container()?;
        let gesture = ScrollEngine::gesture(
            &ScrollEngine::frame_above_keyboard(container, &self.snapshot),
            &self.snapshot.geometry.viewport_in_screen_points,
            direction,
            fraction,
            false,
        )
        .ok_or_else(missing)?;
        self.snapshot = match self.surface.swipe(gesture, &self.snapshot).await? {
            Some(settled) => settled,
            None => self.surface.read().await?,
        };
        Ok(())
    }

    fn visible_rows(&self) -> TrailResult<std::ops::Range<usize>> {
        let frame = self.container()?.frame_in_screen_points;
        let viewport = self.snapshot.geometry.viewport_in_screen_points;
        let height = f64::from(self.frame.image.height());
        let row = |y: f64| ((y - viewport.y) / viewport.height * height).round().clamp(0.0, height) as usize;
        Ok(row(frame.y)..row(frame.y + frame.height))
    }

    async fn step(&mut self, direction: ScrollDirection, fraction: f64) -> TrailResult<Option<Motion>> {
        let before = ScrollEngine::content_signature(self.container()?, &self.snapshot);
        let rows = self.visible_rows()?;
        self.measured = false;
        self.swipe(direction, fraction).await?;
        let shot = self.access.capture_screenshot().await?;
        self.focus.confirm().await?;
        let next = Frame::decode(&shot.png)?;
        // A tab bar can change outside a stationary list. Only discount those pixels
        // when both reads agree on the extent of the container.
        let moved = if rows == self.visible_rows()? && self.frame.matches_in(&next, rows) {
            None
        } else {
            match direction {
                ScrollDirection::Up => next.motion(&self.frame),
                _ => self.frame.motion(&next),
            }?
        };
        if let Some(motion) = moved {
            let dy = i64::from(motion.distance);
            self.position += if direction == ScrollDirection::Up { -dy } else { dy };
        } else if before != ScrollEngine::content_signature(self.container()?, &self.snapshot) {
            // Identical pixels with different elements can be two copies of a recycled row.
            return Err(unreliable());
        }
        self.frame = Arc::new(next);
        self.measured = true;
        Ok(moved)
    }

    async fn restore(&mut self, original: &Frame, signature: &[String], elapsed: u64) -> TrailResult<bool> {
        // A failed gesture or match can leave the device beyond the last measured frame.
        // Recheck it before sending any corrective input.
        if !self.measured {
            self.focus.confirm().await?;
            let current = Frame::decode(&self.access.capture_screenshot().await?.png)?;
            if current.matches(original)
                && ScrollEngine::content_signature(self.container()?, &self.snapshot) == signature
            {
                return Ok(true);
            }
            if !current.matches(&self.frame) {
                return Ok(false);
            }
        }
        let clock = self.access.runtime_clock();
        // Budget the return trip from the actual cost of traversing the list. Keep cleanup
        // short if the client disconnects, even during a long restoration.
        let cleanup_deadline = runtime_deadline(8_000_000_000, clock.as_ref());
        let deadline = runtime_deadline(elapsed.min(30_000_000_000), clock.as_ref()).max(cleanup_deadline);
        let cancelled = self.cancelled;
        let expired = || {
            let now = clock.now();
            now >= deadline || (now >= cleanup_deadline && cancelled.load(Ordering::Acquire))
        };
        // A return swipe can skip a whole screen. At the top we can check the boundary
        // directly, or recognize the original rows and pixels if the platform has no flag.
        if self.started_at_top {
            if self.position == 0 {
                return Ok(self.frame.matches(original));
            }
            for _ in 0..ScrollRequest::MAXIMUM_SWIPES {
                if !self.can_move(ScrollDirection::Up)? {
                    return Ok(true);
                }
                if expired() {
                    return Ok(false);
                }
                let before = ScrollEngine::content_signature(self.container()?, &self.snapshot);
                self.swipe(ScrollDirection::Up, 0.65).await?;
                let after = ScrollEngine::content_signature(self.container()?, &self.snapshot);
                if self.container()?.can_scroll_backward.is_none() && after == signature {
                    let shot = self.access.capture_screenshot().await?;
                    self.focus.confirm().await?;
                    if Frame::decode(&shot.png)?.matches(original) {
                        return Ok(true);
                    }
                }
                if before == after && !self.surface.swipe_moved_pixels().await {
                    break;
                }
            }
            return Ok(!self.can_move(ScrollDirection::Up)?);
        }

        let restored = |run: &Self| run.position.abs() <= 2 && run.frame.matches(original);
        for _ in 0..10 {
            if restored(self) {
                return Ok(true);
            }
            if self.position == 0 || expired() {
                break;
            }
            let direction = if self.position > 0 { ScrollDirection::Up } else { ScrollDirection::Down };
            if !self.can_move(direction)? {
                break;
            }
            let frame = ScrollEngine::frame_above_keyboard(self.container()?, &self.snapshot);
            let viewport = self.snapshot.geometry.viewport_in_screen_points;
            let pixels = frame.height.min(viewport.height) * f64::from(self.frame.image.height()) / viewport.height;
            let fraction = (self.position.unsigned_abs() as f64 / pixels).clamp(0.03, 0.45);
            if self.step(direction, fraction).await?.is_none() {
                break;
            }
        }
        Ok(restored(self))
    }
}
