//! Screen, screenshot and Perception through a Session, and which failures retire its generation.

use std::collections::HashMap;
use std::future::Future;
use std::sync::Arc;

use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_device::DeviceDescriptor;
use trail_runtime::{
    DevicePhysicalOrientation, InputResolution, InputResolutionMethod, PerceptionRequest, PerceptionRole,
    PlatformActionResult, PlatformPerceptionNode, PlatformPerceptionObservation, PlatformScreenshot, ScreenGeometry,
    ScreenPixelSize, ScreenReaderKind, ScreenReaderState, SessionComponentFailure, SessionLifecycleState,
    SessionOperationKind, SessionOwnerRequest,
};
use trail_session::testing::{
    FakeInputFixture, FakeOutputFixture, FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage, FakeStageFault,
    RuntimeConformanceHarness,
};
use trail_session::{DeviceSessionAccess, RuntimeCoordinator};

use crate::output::helpers::{geometry, png_header, point, rect};
use crate::output::support::{device_id, owner as session_owner, runtime_with, started_device};

const APPLICATION_ID: &str = "com.example.app";

fn png() -> Vec<u8> {
    png_header(200, 400)
}

struct Fixture {
    device: DeviceDescriptor,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    runtime: Arc<RuntimeCoordinator>,
}

fn fixture(with_output: bool) -> Fixture {
    fixture_with(with_output, None)
}

fn fixture_with(with_output: bool, screen_reader: Option<ScreenReaderState>) -> Fixture {
    let device = started_device(&device_id("output-device"), "boot-output");
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        with_output.then(output_fixture),
        screen_reader.map(reader_input_fixture),
        None,
    ));
    let harness = runtime_with(vec![adapter.clone()], 100).unwrap();
    Fixture { device, adapter, clock: harness.clock, runtime: harness.runtime }
}

/// An input fixture only so the fake connection reports `reader`.
fn reader_input_fixture(reader: ScreenReaderState) -> FakeInputFixture {
    let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
    resolution.point = Some(point(0.5, 0.5));
    resolution.geometry = Some(geometry());
    let mut input = FakeInputFixture::with_result(PlatformActionResult {
        resolution: Some(resolution),
        resolution_nanoseconds: 10,
        dispatch_nanoseconds: 20,
        touches: Vec::new(),
    });
    input.screen_reader = Some(reader);
    input
}

fn output_fixture() -> FakeOutputFixture {
    let geometry = ScreenGeometry::new(
        rect(0.0, 0.0, 100.0, 200.0),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap();
    let screenshot = PlatformScreenshot::new(png(), geometry, "a".repeat(64)).unwrap();
    let root = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        geometry.viewport_in_screen_points,
        true,
    );
    let mut button =
        PlatformPerceptionNode::new(1, Some(0), PerceptionRole::Button, "Button", rect(10.0, 20.0, 80.0, 44.0), true);
    button.accessibility_identifier = Some("continue".to_owned());
    button.label = Some("Continue".to_owned());
    button.focused = Some(false);
    button.selected = Some(false);
    let observation = PlatformPerceptionObservation::new(APPLICATION_ID, geometry, vec![root, button]);
    FakeOutputFixture::new(geometry, screenshot, HashMap::from([(APPLICATION_ID.to_owned(), observation)]))
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    session_owner(
        trail_runtime::SessionClientKind::Test,
        &format!("output-{suffix}"),
        "output.test",
        &format!("correlation-{suffix}"),
    )
}

async fn with_access<T, F, Fut>(fixture: &Fixture, suffix: &str, operation: F) -> TrailResult<T>
where
    F: Fn(DeviceSessionAccess) -> Fut,
    Fut: Future<Output = TrailResult<T>>,
{
    let owner = owner(suffix);
    fixture.runtime.with_session(&fixture.device.device_id, &owner, SessionOperationKind::Change, operation).await
}

fn fault(code: TrailErrorCode, message: &str) -> Option<FakeStageFault> {
    Some(FakeStageFault::new(TrailError::new(code, message)))
}

async fn shutdown_and_expect_drained(fixture: &Fixture) {
    let report = fixture.runtime.shutdown().await;
    let snapshots = fixture.runtime.session_snapshots();
    let ledger = fixture.adapter.resource_ledger();

    assert_eq!(report.cleanup_failures, Vec::new());
    assert!(snapshots.is_empty());
    assert_eq!(fixture.adapter.active_setup_resource_count(None), 0);
    assert_eq!(fixture.clock.pending_sleeps(), 0);
    assert!(ledger.is_empty());
}

#[tokio::test]
async fn screen_screenshot_and_perception_share_one_session_and_release_its_owner() {
    let fixture = fixture(true);

    let result =
        RuntimeConformanceHarness::exercise_output_slice(&fixture.runtime, &fixture.device.device_id, APPLICATION_ID)
            .await
            .unwrap();

    assert_eq!(result.screen.session_id, result.screenshot.session_id);
    assert_eq!(result.screen.session_id, result.perception.session_id);
    assert_eq!(result.screen.generation, result.screenshot.generation);
    assert_eq!(result.screen.generation, result.perception.generation);
    assert_eq!(result.screenshot.png, png());
    assert_eq!(result.perception.application_id, APPLICATION_ID);
    let element_ids: Vec<&str> = result.perception.elements.iter().map(|element| element.element_id.as_str()).collect();
    assert_eq!(element_ids, ["node-0", "node-1"]);

    let idle = result.final_snapshots.first().unwrap();
    assert_eq!(result.final_snapshots.len(), 1);
    assert_eq!(idle.state, SessionLifecycleState::Ready);
    assert_eq!(idle.refcount, 0);
    assert!(idle.owners.is_empty());
    assert!(idle.claims.is_empty());

    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn an_absent_output_refinement_fails_typed_without_retiring_the_session() {
    let fixture = fixture(false);

    let screen_error = with_access(&fixture, "missing-screen", |access| async move { access.screen_geometry().await })
        .await
        .unwrap_err();
    assert_eq!(screen_error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(screen_error.details, vec![TrailErrorDetail::new("capability", "screen")]);

    let perception_error = with_access(&fixture, "missing-perception", |access| async move {
        access.capture_perception_snapshot(Some(PerceptionRequest::new(APPLICATION_ID)?)).await
    })
    .await
    .unwrap_err();
    assert_eq!(perception_error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(perception_error.details, vec![TrailErrorDetail::new("capability", "perception")]);

    let idle = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    let receipt = with_access(&fixture, "still-healthy", |access| async move { access.ping().await }).await.unwrap();
    assert_eq!(receipt.session_id, idle.session_id);
    assert_eq!(receipt.generation, idle.generation);
    assert_eq!(idle.state, SessionLifecycleState::Ready);
    assert_eq!(idle.refcount, 0);
    assert!(idle.owners.is_empty());
    assert_eq!(idle.last_failure, None);

    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn application_not_foreground_is_semantic_and_preserves_the_live_session() {
    let fixture = fixture(true);

    let error = with_access(&fixture, "background-app", |access| async move {
        access.capture_perception_snapshot(Some(PerceptionRequest::new("com.example.background")?)).await
    })
    .await
    .unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);

    let preserved = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(preserved.state, SessionLifecycleState::Ready);
    assert_eq!(preserved.refcount, 0);
    assert!(preserved.owners.is_empty());
    assert_eq!(preserved.last_failure, None);

    let recovered =
        RuntimeConformanceHarness::exercise_output_slice(&fixture.runtime, &fixture.device.device_id, APPLICATION_ID)
            .await
            .unwrap();
    assert_eq!(recovered.screen.session_id, preserved.session_id);
    assert_eq!(recovered.screen.generation, preserved.generation);

    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn structural_output_faults_retire_the_generation_before_another_is_admitted() {
    for code in [TrailErrorCode::RunnerUnavailable, TrailErrorCode::ProtocolMismatch] {
        let fixture = fixture(true);
        let device_id = &fixture.device.device_id;
        let handle = fixture.runtime.open_session(device_id, &owner(&format!("structural-{code}"))).await.unwrap();
        let retired_session_id = handle.access().session_id().to_owned();
        let retired_generation = handle.access().generation();
        let shutdown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
        shutdown.close();
        fixture.adapter.set_fault(fault(code, "Injected Output fault."), FakeSessionStage::Screen);

        let error = handle.access().screen_geometry().await.unwrap_err();
        assert_eq!(error.code, code);
        shutdown.wait_for_arrivals(1).await;

        let retiring = fixture.runtime.session_snapshots().into_iter().next().unwrap();
        assert_eq!(retiring.session_id, retired_session_id);
        assert_eq!(retiring.generation, retired_generation);
        assert_eq!(retiring.state, SessionLifecycleState::Retiring);
        assert_eq!(retiring.refcount, 0);
        assert!(retiring.owners.is_empty());
        assert_eq!(retiring.last_failure, Some(code));

        fixture.adapter.set_fault(None, FakeSessionStage::Screen);
        shutdown.open();
        let replacement =
            fixture.runtime.open_session(device_id, &owner(&format!("replacement-{code}"))).await.unwrap();
        assert_eq!(replacement.access().generation(), retired_generation + 1);
        assert_ne!(replacement.access().session_id(), retired_session_id);

        handle.close();
        replacement.close();
        shutdown_and_expect_drained(&fixture).await;
    }
}

#[tokio::test]
async fn a_runner_failure_the_connection_contained_keeps_the_session_generation() {
    for code in [TrailErrorCode::RunnerUnavailable, TrailErrorCode::Timeout, TrailErrorCode::ProtocolMismatch] {
        let fixture = fixture(true);
        let handle = fixture
            .runtime
            .open_session(&fixture.device.device_id, &owner(&format!("contained-{code}")))
            .await
            .unwrap();
        let session_id = handle.access().session_id().to_owned();
        let generation = handle.access().generation();
        fixture.adapter.set_fault(
            Some(FakeStageFault::new(TrailError::new(code, "Injected Runner fault.").contained_to_runner())),
            FakeSessionStage::Screen,
        );

        let error = handle.access().screen_geometry().await.unwrap_err();
        assert_eq!(error.code, code);
        assert!(error.is_contained_to_runner());
        assert!(error.retryable);

        let preserved = fixture.runtime.session_snapshots().into_iter().next().unwrap();
        assert_eq!(preserved.session_id, session_id);
        assert_eq!(preserved.generation, generation);
        assert_eq!(preserved.state, SessionLifecycleState::Ready);
        assert_eq!(preserved.last_failure, None);

        fixture.adapter.set_fault(None, FakeSessionStage::Screen);
        let geometry = handle.access().screen_geometry().await.unwrap();
        assert_eq!(geometry.generation, generation);
        handle.close();
        shutdown_and_expect_drained(&fixture).await;
    }
}

#[tokio::test]
async fn a_failure_marked_generation_intact_keeps_the_session_generation() {
    for code in [TrailErrorCode::Timeout, TrailErrorCode::RunnerUnavailable] {
        let fixture = fixture(true);
        let handle =
            fixture.runtime.open_session(&fixture.device.device_id, &owner(&format!("intact-{code}"))).await.unwrap();
        let generation = handle.access().generation();
        fixture.adapter.set_fault(
            Some(FakeStageFault::new(TrailError::new(code, "Injected service timeout.").generation_intact())),
            FakeSessionStage::Screen,
        );

        let error = handle.access().screen_geometry().await.unwrap_err();
        assert_eq!(error.code, code);
        assert!(error.is_generation_intact());
        assert!(error.spares_session());
        assert!(!error.is_contained_to_runner());
        assert!(!error.is_abandoned_runner_read());

        let preserved = fixture.runtime.session_snapshots().into_iter().next().unwrap();
        assert_eq!(preserved.generation, generation);
        assert_eq!(preserved.state, SessionLifecycleState::Ready);
        assert_eq!(preserved.last_failure, None);

        fixture.adapter.set_fault(None, FakeSessionStage::Screen);
        assert_eq!(handle.access().screen_geometry().await.unwrap().generation, generation);
        handle.close();
        shutdown_and_expect_drained(&fixture).await;
    }
}

#[test]
fn the_generation_intact_marker_is_idempotent_and_keeps_code_retryability_and_causes() {
    let base = TrailError::new(TrailErrorCode::Timeout, "Slow.").retryable(false);
    assert!(!base.is_generation_intact());
    assert!(!base.spares_session());

    let marked = base.clone().generation_intact();
    assert!(marked.is_generation_intact());
    assert!(marked.spares_session());
    assert_eq!(marked.code, TrailErrorCode::Timeout);
    assert!(!marked.retryable);
    assert_eq!(marked.message, base.message);
    assert_eq!(marked.clone().generation_intact().details, marked.details);

    let container = TrailError::new(TrailErrorCode::RunnerUnavailable, "Gone.").contained_to_runner();
    assert!(!container.is_generation_intact());
    assert!(container.spares_session());
}

#[tokio::test]
async fn without_the_generation_intact_marker_a_timeout_or_disconnection_retires_as_before() {
    for code in [TrailErrorCode::Timeout, TrailErrorCode::RunnerUnavailable] {
        let fixture = fixture(true);
        let handle =
            fixture.runtime.open_session(&fixture.device.device_id, &owner(&format!("unmarked-{code}"))).await.unwrap();
        let retired_session_id = handle.access().session_id().to_owned();
        let shutdown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
        shutdown.close();
        fixture.adapter.set_fault(fault(code, "Injected service fault."), FakeSessionStage::Screen);

        let error = handle.access().screen_geometry().await.unwrap_err();
        assert_eq!(error.code, code);
        assert!(!error.spares_session());
        shutdown.wait_for_arrivals(1).await;

        let retiring = fixture.runtime.session_snapshots().into_iter().next().unwrap();
        assert_eq!(retiring.session_id, retired_session_id);
        assert_eq!(retiring.state, SessionLifecycleState::Retiring);
        assert_eq!(retiring.last_failure, Some(code));

        fixture.adapter.set_fault(None, FakeSessionStage::Screen);
        shutdown.open();
        handle.close();
        shutdown_and_expect_drained(&fixture).await;
    }
}

#[tokio::test]
async fn a_read_abandoned_with_its_runner_kept_never_retires_the_session_generation() {
    let fixture = fixture(true);
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &owner("abandoned-read")).await.unwrap();
    let generation = handle.access().generation();
    fixture.adapter.set_fault(
        Some(FakeStageFault::new(
            TrailError::new(TrailErrorCode::Timeout, "Injected slow read.").abandoned_runner_read(),
        )),
        FakeSessionStage::Screen,
    );

    let error = handle.access().screen_geometry().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.is_abandoned_runner_read());
    assert!(!error.is_contained_to_runner());

    let preserved = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(preserved.generation, generation);
    assert_eq!(preserved.state, SessionLifecycleState::Ready);
    assert_eq!(preserved.last_failure, None);

    fixture.adapter.set_fault(None, FakeSessionStage::Screen);
    assert_eq!(handle.access().screen_geometry().await.unwrap().generation, generation);
    handle.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn a_result_completed_after_invalidation_is_fenced_and_never_published() {
    let fixture = fixture(true);
    let device_id = &fixture.device.device_id;
    let handle = fixture.runtime.open_session(device_id, &owner("late-output")).await.unwrap();
    let retired_session_id = handle.access().session_id().to_owned();
    let retired_generation = handle.access().generation();
    let screenshot = fixture.adapter.barrier(FakeSessionStage::Screenshot);
    let shutdown = fixture.adapter.barrier(FakeSessionStage::Shutdown);
    screenshot.close();
    shutdown.close();

    let late_capture = {
        let access = handle.access().clone();
        tokio::spawn(async move { access.capture_screenshot().await })
    };
    screenshot.wait_for_arrivals(1).await;
    fixture
        .runtime
        .invalidate_session(device_id, TrailError::new(TrailErrorCode::DeviceChanged, "Device generation changed."));
    shutdown.wait_for_arrivals(1).await;
    screenshot.open();

    let error = late_capture.await.unwrap().unwrap_err();
    assert_eq!(error.code, TrailErrorCode::SessionStale);
    let retiring = fixture.runtime.session_snapshots().into_iter().next().unwrap();
    assert_eq!(retiring.session_id, retired_session_id);
    assert_eq!(retiring.generation, retired_generation);
    assert_eq!(retiring.state, SessionLifecycleState::Retiring);
    assert_eq!(retiring.refcount, 0);
    assert!(retiring.owners.is_empty());

    shutdown.open();
    let replacement = fixture.runtime.open_session(device_id, &owner("after-late-output")).await.unwrap();
    let replacement_capture = replacement.access().capture_screenshot().await.unwrap();
    assert_eq!(replacement_capture.generation, retired_generation + 1);
    assert_eq!(replacement_capture.session_id, replacement.access().session_id());

    handle.close();
    replacement.close();
    shutdown_and_expect_drained(&fixture).await;
}

#[tokio::test]
async fn an_explicit_snapshot_carries_the_devices_screen_reader() {
    let reader = ScreenReaderState::new(true, ScreenReaderKind::VoiceOver);
    let fixture = fixture_with(true, Some(reader.clone()));
    let snapshot = with_access(&fixture, "reader-snapshot", |access| async move {
        access.capture_perception_snapshot(Some(PerceptionRequest::new(APPLICATION_ID)?)).await
    })
    .await
    .unwrap();
    assert_eq!(snapshot.screen_reader, Some(reader.clone()));
    assert_eq!(
        fixture.runtime.screen_reader_states().await,
        HashMap::from([(fixture.device.device_id.clone(), reader)])
    );
    shutdown_and_expect_drained(&fixture).await;
    assert!(fixture.runtime.screen_reader_states().await.is_empty());
}

#[tokio::test]
async fn a_snapshot_of_a_device_without_a_reader_leaves_the_field_out() {
    let fixture = fixture(true);
    let snapshot = with_access(&fixture, "no-reader-snapshot", |access| async move {
        access.capture_perception_snapshot(Some(PerceptionRequest::new(APPLICATION_ID)?)).await
    })
    .await
    .unwrap();
    assert_eq!(snapshot.screen_reader, None);
    assert!(fixture.runtime.screen_reader_states().await.is_empty());
    shutdown_and_expect_drained(&fixture).await;
}
