//! Adapter-neutral exercises a fake or a real adapter must pass the same way.

use trail_base::{DeviceId, TrailResult};
use trail_runtime::{
    ActionReceipt, InputActionRequest, PerceptionRequest, PerceptionSnapshot, ScreenCapture, ScreenInfo, SessionClientKind,
    SessionOperationKind, SessionOwnerRequest, SessionSnapshot,
};

use crate::{RuntimeCoordinator, SessionHandle};

#[derive(Debug, Clone, PartialEq)]
pub struct LifecycleConformanceResult {
    pub first_session_id: String,
    pub second_session_id: String,
    pub generation: u64,
    pub final_snapshots: Vec<SessionSnapshot>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct OutputConformanceResult {
    pub screen: ScreenInfo,
    pub screenshot: ScreenCapture,
    pub perception: PerceptionSnapshot,
    pub final_snapshots: Vec<SessionSnapshot>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct InputConformanceResult {
    pub receipts: Vec<ActionReceipt>,
    pub final_snapshots: Vec<SessionSnapshot>,
}

pub struct RuntimeConformanceHarness;

fn owner(name: &str, operation: &str) -> TrailResult<SessionOwnerRequest> {
    SessionOwnerRequest::new(SessionClientKind::Test, name, operation, name, None)
}

impl RuntimeConformanceHarness {
    /// Adapter-neutral lifecycle: two owners share one generation.
    pub async fn exercise_shared_lifecycle(
        runtime: &RuntimeCoordinator,
        device_id: &DeviceId,
    ) -> TrailResult<LifecycleConformanceResult> {
        // Both opens run to completion before either is judged, so a failure in one cannot orphan
        // the handle the other acquired.
        let (first, second) = tokio::join!(
            Self::acquire(runtime, device_id, "conformance-a"),
            Self::acquire(runtime, device_id, "conformance-b"),
        );
        let checked = async {
            let (first, second) = (first.as_ref().map_err(Clone::clone)?, second.as_ref().map_err(Clone::clone)?);
            first.access().ping().await?;
            second.access().ping().await?;
            Ok::<_, trail_base::TrailError>(LifecycleConformanceResult {
                first_session_id: first.access().session_id().to_owned(),
                second_session_id: second.access().session_id().to_owned(),
                generation: first.access().generation(),
                final_snapshots: Vec::new(),
            })
        }
        .await;
        for handle in [&first, &second].into_iter().flatten() {
            handle.close();
        }
        let result = checked?;
        Ok(LifecycleConformanceResult { final_snapshots: runtime.session_snapshots(), ..result })
    }

    async fn acquire(runtime: &RuntimeCoordinator, device_id: &DeviceId, name: &str) -> TrailResult<SessionHandle> {
        runtime.open_session(device_id, &owner(name, "conformance.hold")?).await
    }

    /// Adapter-neutral Output slice. All three reads are fenced by one Session lease.
    pub async fn exercise_output_slice(
        runtime: &RuntimeCoordinator,
        device_id: &DeviceId,
        application_id: &str,
    ) -> TrailResult<OutputConformanceResult> {
        let request = PerceptionRequest::new(application_id)?;
        let output = runtime
            .with_session(
                device_id,
                &owner("output-conformance", "conformance.output")?,
                SessionOperationKind::Change,
                |access| {
                    let request = request.clone();
                    async move {
                        let screen = access.screen_geometry().await?;
                        let screenshot = access.capture_screenshot().await?;
                        let perception = access.capture_perception_snapshot(Some(request)).await?;
                        Ok(OutputConformanceResult { screen, screenshot, perception, final_snapshots: Vec::new() })
                    }
                },
            )
            .await?;
        Ok(OutputConformanceResult { final_snapshots: runtime.session_snapshots(), ..output })
    }

    /// Adapter-neutral Input slice. Requests share one finite Session and keep their order.
    pub async fn exercise_input_slice(
        runtime: &RuntimeCoordinator,
        device_id: &DeviceId,
        requests: Vec<InputActionRequest>,
    ) -> TrailResult<InputConformanceResult> {
        let receipts = runtime
            .with_session(
                device_id,
                &owner("input-conformance", "conformance.input")?,
                SessionOperationKind::Change,
                |access| {
                    let requests = requests.clone();
                    async move {
                        let mut receipts = Vec::with_capacity(requests.len());
                        for request in requests {
                            receipts.push(access.perform_input(request).await?);
                        }
                        Ok(receipts)
                    }
                },
            )
            .await?;
        Ok(InputConformanceResult { receipts, final_snapshots: runtime.session_snapshots() })
    }
}
