//! Vertical screenshots use the same focused application, settled swipes and target as scroll.

mod indicator;
mod overlap;
mod stroke;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use image::{ImageEncoder, RgbaImage, codecs::png::PngEncoder};
use trail_base::{TrailError, TrailErrorCode, TrailResult, runtime_deadline};
use trail_runtime::{
    InputDuration, LiveScreenFrameConnection, PerceptionElement, PerceptionSnapshot, ScrollDirection, ScrollEngine,
    ScrollRequest, ScrollRunState, ScrollSurface,
};

use super::session_handle::DeviceSessionAccess;
use overlap::Frame;
use stroke::Stroke;

/// The combined image and its stopping condition.
#[derive(Debug)]
pub struct FullPageScreenshot {
    pub png: Vec<u8>,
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
            return Ok(FullPageScreenshot { png: capture.png, pages: 1, stop: "end" });
        };
        // Without directional flags we must probe both edges with a swipe and
        // distinguish elastic motion from a change to the visible rows.
        if target.can_scroll_forward.is_none() && target.can_scroll_backward.is_none() {
            surface.settle_for_capture(capture_timeout);
        }

        let live = self.offers_platform_connection::<dyn LiveScreenFrameConnection>()?;
        let mut run = Run {
            access: self,
            surface: &surface,
            focus: &focus,
            state,
            snapshot,
            frame: Arc::new(Frame::decode(&capture.png)?),
            live,
            deadline,
            cancelled,
        };
        let (pages, stop, output) = run.collect(maximum).await?;
        run.limit()?;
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
        Ok(FullPageScreenshot { png, pages, stop })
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
    live: bool,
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
        let reference = self.frame.clone();
        let mut climbed = false;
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
            if !self.climb().await? {
                break;
            }
            climbed = true;
        }
        let mut output = self.frame.image.clone();
        let mut pages = 1;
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
                break "end";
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
                pages += 1;
            }
        };
        Ok((pages, stop, (pages > 1 || climbed).then_some(output)))
    }

    async fn swipe(&mut self, direction: ScrollDirection, continuous: bool) -> TrailResult<Stroke> {
        let container = self.container()?;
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
        let mut gesture = ScrollEngine::gesture(
            &ScrollEngine::frame_above_keyboard(container, &self.snapshot),
            &self.snapshot.geometry.viewport_in_screen_points,
            direction,
            fraction,
            false,
        )
        .ok_or_else(missing)?;
        gesture.duration = InputDuration::new(duration)?;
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
        let mut stroke = self.swipe(ScrollDirection::Down, continuous).await?;
        let next = self.read_after_swipe().await?;
        if self.stationary(&next, rows, &before)? {
            return Ok(Stroke::default());
        }
        stroke.finish(&self.frame, next.clone())?;
        self.frame = next;
        Ok(stroke)
    }
}
