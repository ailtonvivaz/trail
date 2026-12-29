//! Scrolling through a Session: the one scroll algorithm over this lease's reads and swipes.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use async_trait::async_trait;
use trail_base::{TrailResult, runtime_deadline};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ElementCoverage, ElementObservationConnection, ElementWaitCondition, ElementWaitUntil, GroundedElement,
    InputAction, InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields, PerceptionRequest,
    PerceptionSnapshot, PhysicalInputAction, ScrollDirection, ScrollEngine, ScrollGesture, ScrollOutcome,
    ScrollRequest, ScrollResult, ScrollSurface, SynchronizationMode, SynchronizationSignal, VisualOutputConnection,
};

use super::application_focus::ApplicationFocus;
use super::element_wait_operation::is_missing_platform_connection;
use super::session_handle::DeviceSessionAccess;

static LOG: Logger = Logger::new(Area::Runtime, "scroll");

impl DeviceSessionAccess {
    /// One scroll for CLI, MCP and Desktop, and the one `scroll_into_view` runs before an element
    /// action. Reads Perception with the tap's resolver, swipes inside the container through the
    /// Session's input queue, and judges "reached" with the element wait's own verdict
    /// (`ScrollEngine`).
    pub async fn scroll(&self, request: ScrollRequest) -> TrailResult<ScrollResult> {
        let reader = self.screen_reader_for_action(request.expect_screen_reader).await?;
        let focus = self.operation_focus(request.application_id.as_deref(), false).await?;
        let mut result = self.scroll_body(&request, &focus).await?;
        result.screen_reader = reader;
        Ok(result)
    }

    async fn scroll_body(&self, request: &ScrollRequest, focus: &ApplicationFocus) -> TrailResult<ScrollResult> {
        let surface = self.scroll_surface(request, focus)?;
        let clock = self.runtime_clock();
        let deadline = runtime_deadline(request.timeout_nanoseconds(), clock.as_ref());
        ScrollEngine::run(request, &focus.identifier, deadline, clock.as_ref(), &surface).await
    }

    pub(super) fn scroll_surface<'a>(
        &'a self,
        request: &ScrollRequest,
        focus: &'a ApplicationFocus,
    ) -> TrailResult<SessionScrollSurface<'a>> {
        let application_id = focus.identifier.clone();
        self.validate_reference(request.until.as_ref().map(|until| &until.query), &application_id)?;
        self.validate_reference(request.within.as_ref(), &application_id)?;
        let perception_request = PerceptionRequest::new(application_id.as_str())?;
        // Each swipe settles on its own Perception, which is the next read: the swipe's momentum
        // ends inside it instead of in the next comparison. The screen's pixels join it where the
        // platform samples them (a physical iPhone does not).
        let signal = if self.offers_platform_connection::<dyn VisualOutputConnection>()? {
            SynchronizationSignal::SemanticAndVisual
        } else {
            SynchronizationSignal::Semantic
        };
        let settle = InputCompletionPolicy::new(InputCompletionPolicyFields {
            signal: Some(signal),
            application_id: Some(application_id.clone()),
            timeout_milliseconds: Some(request.timeout_milliseconds.min(3_000)),
            poll_interval_milliseconds: Some(request.timeout_milliseconds.min(100)),
            quiet_window_milliseconds: Some(request.timeout_milliseconds.min(300)),
            ..InputCompletionPolicyFields::mode(SynchronizationMode::Settled)
        })?;
        Ok(SessionScrollSurface {
            access: self,
            focus,
            perception_request,
            settle,
            last_swipe_moved_pixels: AtomicBool::new(false),
        })
    }

    /// The input tools with `scroll_into_view`: the same scroll, until the element is actionable,
    /// before the action. `None` when the request did not ask for it.
    pub(crate) async fn scroll_into_view(
        &self,
        request: &InputActionRequest,
        focus: Option<&ApplicationFocus>,
    ) -> TrailResult<Option<ScrollOutcome>> {
        let (true, InputAction::Element(action), Some(focus)) = (request.scroll_into_view, &request.action, focus)
        else {
            return Ok(None);
        };
        let scroll = ScrollRequest::new(
            Some(focus.identifier.clone()),
            Some(ElementWaitCondition::new(action.query().clone(), ElementWaitUntil::Actionable, None)?),
            ScrollDirection::Auto,
            None,
            ScrollRequest::DEFAULT_MAX_SWIPES,
            ScrollRequest::DEFAULT_TIMEOUT_MILLISECONDS,
            None,
        )?;
        let scrolled = self.scroll_body(&scroll, focus).await?;
        Ok(Some(scrolled.outcome))
    }

    async fn scroll_element_coverage(&self, grounding: &GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        let coverage = self
            .with_platform_connection::<dyn ElementObservationConnection, _, _, _>(|connection| async move {
                connection.element_coverage(grounding).await
            })
            .await;
        match coverage {
            Err(error) if is_missing_platform_connection(&error) => {
                LOG.debug("scroll_coverage_unknown", &[("reason", LogValue::public("no_platform_hit_test"))]);
                Ok(None)
            }
            coverage => coverage,
        }
    }
}

/// The device as the scroll algorithm sees it through this lease.
pub(super) struct SessionScrollSurface<'a> {
    access: &'a DeviceSessionAccess,
    focus: &'a ApplicationFocus,
    perception_request: PerceptionRequest,
    settle: InputCompletionPolicy,
    /// Whether the last swipe left the pixels different, read by the algorithm when the
    /// accessibility tree says it moved nothing.
    last_swipe_moved_pixels: AtomicBool,
}

impl SessionScrollSurface<'_> {
    /// Follow motion on the stream, then read the tree once for the next gesture.
    /// Without visual samples the tree itself must settle through the indicator fade.
    pub(super) fn settle_for_capture(&mut self, capture_timeout: u64) {
        if self.settle.signal == SynchronizationSignal::SemanticAndVisual {
            self.settle.signal = SynchronizationSignal::Visual;
            self.settle.quiet_window_milliseconds = capture_timeout.min(180);
            self.settle.visual_difference_threshold_permille = 6;
        } else {
            self.settle.timeout_milliseconds = capture_timeout.min(4_500);
            self.settle.quiet_window_milliseconds = capture_timeout.min(1_300);
        }
    }
}

#[async_trait]
impl ScrollSurface for SessionScrollSurface<'_> {
    async fn read(&self) -> TrailResult<Arc<PerceptionSnapshot>> {
        self.focus.confirm().await?;
        let screen = self.access.capture_perception_snapshot(Some(self.perception_request.clone())).await?;
        self.focus.confirm().await?;
        Ok(Arc::new(screen))
    }

    async fn swipe(
        &self,
        gesture: ScrollGesture,
        before: &Arc<PerceptionSnapshot>,
    ) -> TrailResult<Option<Arc<PerceptionSnapshot>>> {
        let request = InputActionRequest::new(
            uuid::Uuid::new_v4().to_string(),
            InputAction::Physical(PhysicalInputAction::Swipe {
                from: gesture.from,
                to: gesture.to,
                duration: gesture.duration,
            }),
            self.settle.clone(),
            false,
            None,
            true,
        )?;
        let receipt = self.access.perform_scroll_swipe(request, self.focus, before.clone()).await?;
        self.focus.confirm().await?;
        let synchronization = receipt.synchronization.as_deref();
        self.last_swipe_moved_pixels
            .store(synchronization.is_some_and(|result| result.visual_difference_remains), Ordering::SeqCst);
        Ok(synchronization
            .filter(|result| result.snapshot_after_settling().is_some())
            .and_then(|result| result.terminal_snapshot.clone()))
    }

    async fn probe_coverage(&self, grounding: GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        self.access.scroll_element_coverage(&grounding).await
    }

    async fn swipe_moved_pixels(&self) -> bool {
        self.last_swipe_moved_pixels.load(Ordering::SeqCst)
    }
}
