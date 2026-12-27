//! The fold of a multi-panel device through its Session: reads, changes and drives as ordered
//! mutations, and a panel that lights late or not at all.

use std::sync::Arc;

use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailErrorDetail};
use trail_device::{
    DeviceDescriptor, DeviceFoldChangeRequest, DeviceFoldDrive, DeviceFoldState, DeviceFoldTarget, DevicePose,
};
use trail_runtime::{
    DevicePhysicalOrientation, DevicePosture, SessionClientKind, SessionOperationKind, SessionOwnerRequest,
};
use trail_session::testing::{FakeFoldFixture, FakeSessionAdapter};
use trail_session::{DeviceSessionAccess, RuntimeCoordinator};

use crate::devices::support::{Harness, device_id, owner, runtime_with, started_device};

const fn milliseconds(value: u64) -> u64 {
    value * 1_000_000
}

fn device() -> DeviceDescriptor {
    started_device(&device_id("duo-device"), "boot-duo")
}

fn fold_owner(suffix: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, &format!("fold-{suffix}"), "fold.test", &format!("correlation-{suffix}"))
}

fn state(
    posture: DevicePosture,
    hinge: f64,
    display: i64,
    orientation: Option<DevicePhysicalOrientation>,
) -> DeviceFoldState {
    DeviceFoldState::new(posture, Some(hinge), display, 2, orientation, DevicePose::ALL).unwrap()
}

fn change(target: DeviceFoldTarget, sweep_milliseconds: u64) -> DeviceFoldChangeRequest {
    DeviceFoldChangeRequest::new(target, None, sweep_milliseconds).unwrap()
}

fn runtime(fixture: Option<Arc<FakeFoldFixture>>) -> (Harness, DeviceDescriptor) {
    let device = device();
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-simulator",
        DeviceNamespace::IosSimulator,
        vec![device.clone()],
        None,
        None,
        fixture,
    ));
    (runtime_with(vec![adapter], 0).unwrap(), device)
}

/// A fold that never lights the panel a change waits for.
fn stuck_fixture() -> Arc<FakeFoldFixture> {
    Arc::new(FakeFoldFixture::new(state(DevicePosture::Folded, 0.0, 1, None), |_, _| {
        Err(TrailError::new(TrailErrorCode::Timeout, "The lit panel did not settle."))
    }))
}

async fn change_to_book(
    runtime: &Arc<RuntimeCoordinator>,
    device: &DeviceDescriptor,
    suffix: &str,
) -> trail_base::TrailResult<trail_device::DeviceFoldReceipt> {
    runtime
        .with_session(&device.device_id, &fold_owner(suffix), SessionOperationKind::Change, |access| async move {
            access
                .change_fold(change(
                    DeviceFoldTarget::Pose(DevicePose::Book),
                    DeviceFoldChangeRequest::DEFAULT_SWEEP_MILLISECONDS,
                ))
                .await
        })
        .await
}

#[tokio::test]
async fn a_session_without_a_hinge_refuses_fold_reads_and_changes() {
    let (harness, device) = runtime(None);
    for operation in ["read", "change"] {
        let outcome = harness
            .runtime
            .with_session(
                &device.device_id,
                &fold_owner(operation),
                SessionOperationKind::Change,
                |access: DeviceSessionAccess| async move {
                    if operation == "read" {
                        return access.fold_state().await.map(|observation| observation.generation);
                    }
                    access
                        .change_fold(change(
                            DeviceFoldTarget::Posture(DevicePosture::Unfolded),
                            DeviceFoldChangeRequest::DEFAULT_SWEEP_MILLISECONDS,
                        ))
                        .await
                        .map(|receipt| receipt.sequence)
                },
            )
            .await;
        let error = outcome.expect_err(operation);
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable, "{operation}");
        assert_eq!(error.details, vec![TrailErrorDetail::new("capability", "fold")], "{operation}");
    }
    harness.runtime.shutdown().await;
}

#[tokio::test]
async fn a_fold_change_is_an_ordered_mutation_that_reports_before_and_after() {
    let fixture = Arc::new(FakeFoldFixture::new(state(DevicePosture::Folded, 0.0, 1, None), |request, current| {
        let lit = request.target.expected_posture().unwrap_or(current.posture);
        DeviceFoldState::new(
            lit,
            Some(request.target.angle_degrees()),
            if lit == DevicePosture::Folded { 1 } else { 3 },
            2,
            request.target.orientation().or(current.orientation),
            DevicePose::ALL,
        )
    }));
    let (harness, device) = runtime(Some(fixture));
    let (read, unfold, halfway, laptop) = harness
        .runtime
        .with_session(&device.device_id, &fold_owner("change"), SessionOperationKind::Change, |access| async move {
            let read = access.fold_state().await?;
            let unfold = access
                .change_fold(change(
                    DeviceFoldTarget::Posture(DevicePosture::Unfolded),
                    DeviceFoldChangeRequest::DEFAULT_SWEEP_MILLISECONDS,
                ))
                .await?;
            let halfway = access.change_fold(change(DeviceFoldTarget::Angle(60.0), 0)).await?;
            let laptop = access.change_fold(change(DeviceFoldTarget::Pose(DevicePose::Laptop), 0)).await?;
            Ok((read, unfold, halfway, laptop))
        })
        .await
        .unwrap();

    assert_eq!(read.state.posture, DevicePosture::Folded);
    assert_eq!(unfold.before.posture, DevicePosture::Folded);
    assert_eq!(unfold.after.posture, DevicePosture::Unfolded);
    assert_eq!(unfold.after.display_identifier, 3);
    assert_eq!(halfway.after.hinge_angle_degrees, Some(60.0));
    assert_eq!(laptop.after.pose(), Some(DevicePose::Laptop));
    assert_eq!(laptop.after.orientation, Some(DevicePhysicalOrientation::LandscapeLeft));
    assert_eq!([unfold.sequence, halfway.sequence, laptop.sequence], [1, 2, 3]);
    harness.runtime.shutdown().await;
}

#[tokio::test]
async fn a_fold_drive_applies_at_once_as_an_ordered_mutation_and_rejects_invalid_values() {
    let fixture =
        Arc::new(FakeFoldFixture::new(
            state(DevicePosture::Unfolded, 180.0, 3, None),
            |_, current| Ok(current.clone()),
        ));
    let (harness, device) = runtime(Some(fixture.clone()));
    let sequences = harness
        .runtime
        .with_session(&device.device_id, &fold_owner("drive"), SessionOperationKind::Change, |access| async move {
            let hinge = access.drive_fold(DeviceFoldDrive::Hinge { degrees: 120.0 }).await?;
            let turn = access.set_device_orientation(DevicePhysicalOrientation::LandscapeRight).await?;
            for invalid in [DeviceFoldDrive::Hinge { degrees: 190.0 }, DeviceFoldDrive::Hinge { degrees: f64::NAN }] {
                let error = access.drive_fold(invalid).await.expect_err("An invalid drive was applied");
                assert_eq!(error.code, TrailErrorCode::InvalidArgument);
            }
            let error = access
                .set_device_orientation(DevicePhysicalOrientation::FaceUp)
                .await
                .expect_err("A flat orientation was applied");
            assert_eq!(error.code, TrailErrorCode::InvalidArgument);
            Ok([hinge.sequence, turn.sequence])
        })
        .await
        .unwrap();

    assert_eq!(sequences, [1, 2]);
    assert_eq!(fixture.drives(), vec![DeviceFoldDrive::Hinge { degrees: 120.0 }]);
    assert_eq!(fixture.turns(), vec![DevicePhysicalOrientation::LandscapeRight]);
    harness.runtime.shutdown().await;
}

#[tokio::test]
async fn a_panel_that_does_not_light_fails_the_change_instead_of_hiding_it() {
    let (harness, device) = runtime(Some(stuck_fixture()));
    let runtime = harness.runtime.clone();
    let change = tokio::spawn(async move { change_to_book(&runtime, &device, "stuck").await });
    // The change timed out: three late reads, 700 ms apart, find the panel still dark.
    for wake in [700, 1_400, 2_100] {
        harness.clock.advance_to_sleep_until(milliseconds(wake)).await;
    }
    let error = change.await.unwrap().expect_err("A panel that did not light completed the change");
    assert_eq!(error.code, TrailErrorCode::Timeout);
    harness.runtime.shutdown().await;
}

#[tokio::test]
async fn a_panel_that_lights_just_after_the_wait_gives_up_completes_the_change() {
    let fixture = stuck_fixture();
    fixture.lights_late(state(DevicePosture::Unfolded, 131.0, 3, None));
    let (harness, device) = runtime(Some(fixture));
    let runtime = harness.runtime.clone();
    let change = tokio::spawn(async move { change_to_book(&runtime, &device, "late").await });
    // The first late read finds the panel lit.
    harness.clock.advance_to_sleep_until(milliseconds(700)).await;
    let receipt = change.await.unwrap().unwrap();
    assert_eq!(receipt.before.posture, DevicePosture::Folded);
    assert_eq!(receipt.after.posture, DevicePosture::Unfolded);
    assert_eq!(receipt.after.pose(), Some(DevicePose::Book));
    harness.runtime.shutdown().await;
}

#[tokio::test]
async fn a_connection_reporting_another_panel_than_the_one_it_waited_for_is_a_contract_break() {
    let fixture = Arc::new(FakeFoldFixture::new(state(DevicePosture::Folded, 0.0, 1, None), |request, current| {
        DeviceFoldState::new(
            current.posture,
            Some(request.target.angle_degrees()),
            current.display_identifier,
            2,
            None,
            DevicePose::ALL,
        )
    }));
    let (harness, device) = runtime(Some(fixture));
    let error = harness
        .runtime
        .with_session(&device.device_id, &fold_owner("wrong"), SessionOperationKind::Change, |access| async move {
            access
                .change_fold(change(
                    DeviceFoldTarget::Posture(DevicePosture::Unfolded),
                    DeviceFoldChangeRequest::DEFAULT_SWEEP_MILLISECONDS,
                ))
                .await
        })
        .await
        .expect_err("A wrong panel produced a receipt");
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
    harness.runtime.shutdown().await;
}
