//! The element wait: the element read on Perception with the tap's resolver, through the
//! synchronization engine's element loop.

use std::sync::Arc;

use trail_base::{TrailError, TrailErrorCode, TrailResult, runtime_deadline};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ElementCoverage, ElementObservationConnection, ElementRead, ElementSighting, ElementWaitCondition, GroundedElement,
    PerceptionRequest, SynchronizationEngine, SynchronizationMode, SynchronizationResult, SynchronizationSignal,
    SynchronizationTiming, SynchronizationWaitRequest,
};

use super::application_focus::ApplicationFocus;
use super::session_handle::DeviceSessionAccess;

static LOG: Logger = Logger::new(Area::Runtime, "synchronization");

impl DeviceSessionAccess {
    /// `wait element`: one implementation for CLI, MCP and Desktop. Reads the element on
    /// Perception with the tap's resolver, through the synchronization engine's element loop.
    pub(crate) async fn wait_for_element(
        &self,
        request: &SynchronizationWaitRequest,
        condition: &ElementWaitCondition,
        focus: &ApplicationFocus,
    ) -> TrailResult<SynchronizationResult> {
        let clock = self.runtime_clock();
        let deadline = runtime_deadline(request.policy.timeout_nanoseconds(), clock.as_ref());
        let perception_request = PerceptionRequest::new(focus.identifier.as_str())?;
        let perception_request = &perception_request;
        let run = SynchronizationEngine::observe_element(
            condition,
            &request.policy,
            deadline,
            clock.as_ref(),
            move || async move {
                focus.confirm().await?;
                let snapshot = self.capture_perception_snapshot(Some(perception_request.clone())).await?;
                focus.confirm().await?;
                Ok(ElementRead {
                    sighting: ElementSighting::perception(&condition.query, &snapshot),
                    snapshot: Some(Arc::new(snapshot)),
                })
            },
            move |grounding: GroundedElement| async move { self.platform_element_coverage(&grounding).await },
        )
        .await;
        let mut result = SynchronizationResult::new(
            SynchronizationMode::Element,
            run.terminal,
            SynchronizationTiming {
                first_change_nanoseconds: None,
                settle_nanoseconds: None,
                total_nanoseconds: run.total_nanoseconds,
            },
        );
        result.signal = SynchronizationSignal::Semantic;
        result.changed = run.state_changed;
        result.observation_count = run.observation_count;
        result.terminal_snapshot = run.last_snapshot;
        result.failure_code = run.failure_code.or(run.last_read_error);
        result.failure_contained =
            if run.failure_code.is_none() { run.last_read_error.is_some() } else { run.failure_contained };
        result.element = run.outcome;
        Ok(result)
    }

    async fn platform_element_coverage(&self, grounding: &GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        let coverage = self
            .with_platform_connection::<dyn ElementObservationConnection, _, _, _>(|connection| async move {
                connection.element_coverage(grounding).await
            })
            .await;
        match coverage {
            Err(error) if is_missing_platform_connection(&error) => {
                LOG.debug("element_wait_coverage_unknown", &[("reason", LogValue::public("no_platform_hit_test"))]);
                Ok(None)
            }
            coverage => coverage,
        }
    }
}

/// The Session connection does not implement the borrowed platform capability (the error
/// `with_platform_connection` raises before running anything).
pub(crate) fn is_missing_platform_connection(error: &TrailError) -> bool {
    error.code == TrailErrorCode::CapabilityUnavailable
        && error.details.iter().any(|detail| detail.key == "capability" && detail.value == "platformConnection")
}
