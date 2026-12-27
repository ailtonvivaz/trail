use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailErrorDetail};
use trail_device::{DeviceDescriptor, DeviceObservedState};
use trail_runtime::{
    ApplicationTarget, ElementInputAction, ElementQuery, ElementQueryFields, InputAction, InputActionRequest,
    InputCompletionPolicy, InputDuration, InputKey, InputOutcome, InputResolution, InputResolutionMethod,
    NormalizedPoint, PerceptionRole, PhysicalInputAction, PlatformActionResult, PlatformPerceptionNode,
    PlatformPerceptionObservation, ScreenRect, SessionClientKind, SessionLifecycleState, SessionOperationKind,
    SessionOwnerRequest,
};
use trail_session::RuntimeCoordinator;
use trail_session::testing::{
    FakeInputFixture, FakeOutputFixture, FakeSessionAdapter, FakeSessionStage, FakeStageBarrier, FakeStageFault,
    RuntimeConformanceHarness,
};

use crate::input_apps::common::{capture_trail_error, screenshot, small_geometry};
use crate::input_apps::support::{owner, runtime_with, started_device};

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    runtime: Arc<RuntimeCoordinator>,
}

fn make_fixture(with_input: bool) -> Fixture {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "input-device").unwrap();
    let device = started_device(&device_id, "boot-input");
    let point = NormalizedPoint::new(0.5, 0.5).unwrap();
    let geometry = small_geometry();
    let input_fixture = with_input.then(|| {
        let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
        resolution.point = Some(point);
        resolution.geometry = Some(geometry);
        FakeInputFixture::with_result(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds: 10,
            dispatch_nanoseconds: 20,
            touches: Vec::new(),
        })
    });
    let application_id = "com.example.app";
    let mut field = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::TextField,
        "TextField",
        ScreenRect::new(10.0, 20.0, 80.0, 44.0).unwrap(),
        true,
    );
    field.accessibility_identifier = Some("field".to_owned());
    let perception = PlatformPerceptionObservation::new(
        application_id,
        geometry,
        vec![
            PlatformPerceptionNode::new(
                0,
                None,
                PerceptionRole::Application,
                "Application",
                geometry.viewport_in_screen_points,
                true,
            ),
            field,
        ],
    );
    let output_fixture = FakeOutputFixture::new(
        geometry,
        screenshot(200, 400, geometry),
        HashMap::from([(application_id.to_owned(), perception)]),
    );
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        Some(output_fixture),
        input_fixture,
        None,
    ));
    let runtime = runtime_with(vec![adapter.clone()], 0).unwrap().runtime;
    Fixture { device, adapter, runtime }
}

fn action_id(suffix: u32) -> String {
    format!("00000000-0000-0000-0000-{suffix:012}")
}

fn request(suffix: u32, action: InputAction) -> InputActionRequest {
    InputActionRequest::new(action_id(suffix), action, InputCompletionPolicy::dispatch(), false, None, false).unwrap()
}

fn requests() -> Vec<InputActionRequest> {
    let point = NormalizedPoint::new(0.25, 0.75).unwrap();
    let end = NormalizedPoint::new(0.75, 0.25).unwrap();
    let query = ElementQuery::new(ElementQueryFields {
        accessibility_identifier: Some("field".to_owned()),
        ..ElementQueryFields::default()
    })
    .unwrap();
    let duration = InputDuration::new(650).unwrap();
    vec![
        request(1, InputAction::Physical(PhysicalInputAction::Tap { point })),
        request(2, InputAction::Physical(PhysicalInputAction::DoubleTap { point })),
        request(
            3,
            InputAction::Physical(PhysicalInputAction::Swipe {
                from: point,
                to: end,
                duration: InputDuration::new(300).unwrap(),
            }),
        ),
        request(
            4,
            InputAction::Physical(PhysicalInputAction::PressKey { key: InputKey::Return, modifiers: HashSet::new() }),
        ),
        request(
            5,
            InputAction::Element(Box::new(ElementInputAction::LongPress {
                application: ApplicationTarget::identifier("com.example.app").unwrap(),
                query,
                duration,
            })),
        ),
    ]
}

fn input_owner(suffix: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, &format!("input-{suffix}"), "input.test", &format!("correlation-{suffix}"))
}

fn input_details(fixture: &Fixture) -> Vec<String> {
    fixture
        .adapter
        .recorded_events()
        .into_iter()
        .filter(|event| event.stage == FakeSessionStage::Input)
        .map(|event| event.detail)
        .collect()
}

async fn shutdown_and_expect_drained(fixture: &Fixture) {
    let report = fixture.runtime.shutdown().await;
    assert!(report.cleanup_failures.is_empty());
    assert!(fixture.runtime.session_snapshots().is_empty());
    assert!(fixture.adapter.resource_ledger().is_empty());
}

#[tokio::test]
async fn all_input_actions_share_one_session_and_receive_fifo_receipts() {
    let fixture = make_fixture(true);
    let requests = requests();
    let result =
        RuntimeConformanceHarness::exercise_input_slice(&fixture.runtime, &fixture.device.device_id, requests.clone())
            .await
            .unwrap();

    assert_eq!(result.receipts.len(), requests.len());
    let sequences: Vec<u64> = result.receipts.iter().map(|receipt| receipt.sequence).collect();
    assert_eq!(sequences, (1..=requests.len() as u64).collect::<Vec<_>>());
    let sessions: HashSet<&str> = result.receipts.iter().map(|receipt| receipt.session_id.as_str()).collect();
    assert_eq!(sessions.len(), 1);
    let generations: HashSet<u64> = result.receipts.iter().map(|receipt| receipt.generation).collect();
    assert_eq!(generations, HashSet::from([1]));
    assert!(result.receipts.iter().all(|receipt| receipt.outcome == InputOutcome::Performed));
    let kinds: Vec<_> = result.receipts.iter().map(|receipt| receipt.kind).collect();
    assert_eq!(kinds, requests.iter().map(|request| request.action.summary().kind).collect::<Vec<_>>());

    let idle = result.final_snapshots.first().unwrap();
    assert_eq!(idle.refcount, 0);
    assert!(idle.owners.is_empty());
    assert!(idle.claims.is_empty());
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn absent_input_refinement_fails_typed_and_preserves_the_session() {
    let fixture = make_fixture(false);
    let error = capture_trail_error(fixture.runtime.with_session(
        &fixture.device.device_id,
        &input_owner("missing"),
        SessionOperationKind::Change,
        |access| async move { access.perform_input(requests().remove(0)).await },
    ))
    .await;
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.details, vec![TrailErrorDetail::new("capability", "input")]);

    let healthy = fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &input_owner("healthy"),
            SessionOperationKind::Change,
            |access| async move { access.ping().await },
        )
        .await
        .unwrap();
    assert_eq!(healthy.generation, 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn a_better_route_retires_an_idle_session_as_device_changed_the_next_lease_opens_a_new_generation() {
    let fixture = make_fixture(true);
    let device_id = fixture.device.device_id.clone();
    let handle = fixture.runtime.open_session(&device_id, &input_owner("route-idle")).await.unwrap();

    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Started), &device_id);
    // The default adapter answer (no better route) never retires.
    assert!(fixture.runtime.retire_sessions_of_stopped_devices().await.is_empty());
    handle.access().ping().await.unwrap();

    fixture.adapter.set_preferred_route_available(true, &device_id);
    fixture.runtime.retire_sessions_of_stopped_devices().await;
    let error = handle.access().ping().await.expect_err("The Session should have moved to the preferred route");
    assert_eq!(error.code, TrailErrorCode::SessionStale);
    handle.close();
    fixture.adapter.set_preferred_route_available(false, &device_id);
    let next = fixture.runtime.open_session(&device_id, &input_owner("route-next")).await.unwrap();
    assert!(next.access().generation() > handle.access().generation());
    next.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn a_better_route_waits_for_the_running_and_queued_actions_then_retires_the_session() {
    let fixture = make_fixture(true);
    let device_id = fixture.device.device_id.clone();
    let handle = fixture.runtime.open_session(&device_id, &input_owner("route-busy")).await.unwrap();

    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Started), &device_id);
    let input = fixture.adapter.barrier(FakeSessionStage::Input);
    input.close();
    let mut requests = requests();
    let (first_request, second_request) = (requests.remove(0), requests.remove(0));
    let access = handle.access().clone();
    let first = tokio::spawn(async move { access.perform_input(first_request).await });
    input.wait_for_arrivals(1).await;
    let access = handle.access().clone();
    let second = tokio::spawn(async move { access.perform_input(second_request).await });
    tokio::task::yield_now().await;

    fixture.adapter.set_preferred_route_available(true, &device_id);
    fixture.runtime.retire_sessions_of_stopped_devices().await;
    // Still alive: the action in flight is not cut.
    assert_eq!(
        fixture.runtime.session_snapshots().first().map(|snapshot| snapshot.state),
        Some(SessionLifecycleState::Ready)
    );

    input.open();
    // Both actions complete successfully, then the Session retires.
    first.await.unwrap().unwrap();
    second.await.unwrap().unwrap();
    let error = handle.access().ping().await.expect_err("The Session should retire once the actions drained");
    assert_eq!(error.code, TrailErrorCode::SessionStale);
    handle.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn a_better_route_waits_for_a_finite_operation_in_flight_a_read_then_retires_the_session() {
    let fixture = make_fixture(true);
    let device_id = fixture.device.device_id.clone();
    fixture.adapter.set_live_power_state(Some(DeviceObservedState::Started), &device_id);
    let release = Arc::new(FakeStageBarrier::new(false));
    let operation = tokio::spawn({
        let runtime = fixture.runtime.clone();
        let device_id = device_id.clone();
        let release = release.clone();
        async move {
            runtime
                .with_session(&device_id, &input_owner("route-read"), SessionOperationKind::Change, |access| {
                    let release = release.clone();
                    async move {
                        release.arrive_and_wait().await;
                        // The read after the route showed up still runs on its own generation.
                        Ok(access.ping().await?.generation)
                    }
                })
                .await
        }
    });
    release.wait_for_arrivals(1).await;

    fixture.adapter.set_preferred_route_available(true, &device_id);
    fixture.runtime.retire_sessions_of_stopped_devices().await;
    assert_eq!(
        fixture.runtime.session_snapshots().first().map(|snapshot| snapshot.state),
        Some(SessionLifecycleState::Ready)
    );

    release.open();
    assert_eq!(operation.await.unwrap().unwrap(), 1);
    // Released: the deferred move ran, so the next operation opens a new generation.
    fixture.adapter.set_preferred_route_available(false, &device_id);
    let next = fixture
        .runtime
        .with_session(&device_id, &input_owner("route-after"), SessionOperationKind::Change, |access| async move {
            Ok(access.ping().await?.generation)
        })
        .await
        .unwrap();
    assert!(next > 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn concurrent_mutations_execute_fifo() {
    let fixture = make_fixture(true);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &input_owner("fifo")).await.unwrap();
    let input = fixture.adapter.barrier(FakeSessionStage::Input);
    input.close();
    let mut requests = requests();
    let (first_request, second_request) = (requests.remove(0), requests.remove(0));

    let access = handle.access().clone();
    let first = tokio::spawn(async move { access.perform_input(first_request).await });
    input.wait_for_arrivals(1).await;
    let access = handle.access().clone();
    let second = tokio::spawn(async move { access.perform_input(second_request).await });
    tokio::task::yield_now().await;
    assert_eq!(input_details(&fixture).len(), 1);

    input.open();
    let (first_receipt, second_receipt) = tokio::join!(first, second);
    let (first_receipt, second_receipt) = (first_receipt.unwrap().unwrap(), second_receipt.unwrap().unwrap());
    assert_eq!([first_receipt.sequence, second_receipt.sequence], [1, 2]);
    assert_eq!(input_details(&fixture), ["physical:tap", "physical:doubleTap"]);

    handle.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn cancelling_a_running_action_does_not_admit_the_next_action_before_terminal() {
    let fixture = make_fixture(true);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &input_owner("cancel")).await.unwrap();
    let input = fixture.adapter.barrier(FakeSessionStage::Input);
    input.close();
    let mut requests = requests();
    let (first_request, second_request) = (requests.remove(0), requests.remove(0));

    let access = handle.access().clone();
    let first = tokio::spawn(async move { access.perform_input(first_request).await });
    input.wait_for_arrivals(1).await;
    let access = handle.access().clone();
    let second = tokio::spawn(async move { access.perform_input(second_request).await });
    first.abort();
    tokio::task::yield_now().await;
    assert_eq!(input_details(&fixture).len(), 1);

    input.open();
    // The cancelled running action does not publish its receipt.
    assert!(first.await.unwrap_err().is_cancelled());
    let second_receipt = second.await.unwrap().unwrap();
    assert_eq!(second_receipt.sequence, 2);

    handle.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn known_semantic_input_failure_preserves_the_generation() {
    let fixture = make_fixture(true);
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::TargetNotFound, "Target is absent."))),
        FakeSessionStage::Input,
    );
    let error = capture_trail_error(fixture.runtime.with_session(
        &fixture.device.device_id,
        &input_owner("semantic"),
        SessionOperationKind::Change,
        |access| async move { access.perform_input(requests().remove(0)).await },
    ))
    .await;
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    fixture.adapter.set_fault(None, FakeSessionStage::Input);

    let receipt = fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &input_owner("after-semantic"),
            SessionOperationKind::Change,
            |access| async move { access.perform_input(requests().remove(1)).await },
        )
        .await
        .unwrap();
    assert_eq!(receipt.generation, 1);
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn unknown_action_outcome_retires_the_generation_without_retry() {
    let fixture = make_fixture(true);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &input_owner("unknown")).await.unwrap();
    let shutdown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    shutdown.close();
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "The action ACK was lost."))),
        FakeSessionStage::Input,
    );

    let error = capture_trail_error(handle.access().perform_input(requests().remove(0))).await;
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(!error.retryable);
    shutdown.wait_for_arrivals(1).await;
    let retiring = fixture.runtime.session_snapshots().remove(0);
    assert_eq!(retiring.state, SessionLifecycleState::Retiring);
    assert_eq!(retiring.generation, 1);
    assert_eq!(retiring.last_failure, Some(TrailErrorCode::ActionOutcomeUnknown));
    assert_eq!(input_details(&fixture).len(), 1);

    fixture.adapter.set_fault(None, FakeSessionStage::Input);
    shutdown.open();
    let replacement =
        fixture.runtime.open_session(&fixture.device.device_id, &input_owner("replacement")).await.unwrap();
    assert_eq!(replacement.access().generation(), 2);
    handle.close();
    replacement.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn device_presentation_is_refused_by_adapters_without_a_host_ui() {
    let fixture = make_fixture(true);
    let error = capture_trail_error(fixture.runtime.present_device(&fixture.device.device_id)).await;
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    shutdown_and_expect_drained(&fixture).await;
}
