//! The device's fold, rotation lock and how it is held.

use std::sync::Arc;

use serde_json::json;
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_device::{DeviceFoldState, DevicePose};
use trail_runtime::{DevicePosture, SessionClientKind, SessionOwnerRequest};
use trail_session::testing::FakeFoldFixture;

use crate::support::{CORRELATION, DEVICE, Daemon, client};

fn folded() -> DeviceFoldState {
    DeviceFoldState::new(DevicePosture::Folded, Some(0.0), 1, 2, None, DevicePose::ALL).unwrap()
}

/// A device that reaches whatever posture it is asked for.
fn obedient() -> Arc<FakeFoldFixture> {
    Arc::new(FakeFoldFixture::new(folded(), |request, current| {
        let posture = request.target.expected_posture().unwrap_or(current.posture);
        DeviceFoldState::new(
            posture,
            Some(request.target.angle_degrees()),
            if posture == DevicePosture::Folded { 1 } else { 3 },
            2,
            request.target.orientation().or(current.orientation),
            DevicePose::ALL,
        )
    }))
}

#[tokio::test]
async fn a_fold_is_read_changed_and_read_again() {
    let daemon = Daemon::with_fold(obedient());
    let read = daemon.json("getDeviceFold", &client(json!({}))).await;
    assert_eq!(read["deviceId"], DEVICE);
    assert_eq!(read["state"]["posture"], "folded");
    assert_eq!(read["metadata"]["correlationId"], CORRELATION);

    let changed = daemon.json("changeDeviceFold", &client(json!({ "posture": "unfolded" }))).await;
    assert_eq!(changed["deviceId"], DEVICE);
    assert_eq!(changed["before"]["posture"], "folded");
    assert_eq!(changed["after"]["posture"], "unfolded");

    let again = daemon.json("getDeviceFold", &client(json!({}))).await;
    assert_eq!(again["state"]["posture"], "unfolded");
    assert_eq!(again["state"]["hingeAngleDegrees"], 180);
    daemon.assert_idle();
}

#[tokio::test]
async fn a_fold_change_names_one_target_before_the_device_is_asked() {
    let daemon = Daemon::with_fold(obedient());
    for body in [json!({}), json!({ "posture": "folded", "pose": "book" })] {
        let refused = daemon.refusal("changeDeviceFold", &client(body)).await;
        assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    }
    assert_eq!(daemon.application.session_snapshots().unwrap(), []);
}

/// A change that fails may still have moved the device: whoever draws its screen reads again.
#[tokio::test]
async fn a_failed_fold_still_tells_who_draws_the_screen() {
    let daemon = Daemon::with_fold(Arc::new(FakeFoldFixture::new(folded(), |_, _| {
        Err(TrailError::new(TrailErrorCode::Timeout, "The lit panel did not settle."))
    })));
    let device_id = DeviceId::parse(DEVICE).unwrap();
    let owner =
        SessionOwnerRequest::new(SessionClientKind::Test, "geometry", "screen.geometry", CORRELATION, None).unwrap();
    let mut geometry = daemon.application.observe_screen_geometry_changes(&device_id, &owner);

    let failed = daemon.refusal("changeDeviceFold", &client(json!({ "posture": "unfolded" }))).await;
    assert_eq!(failed.code, TrailErrorCode::Timeout);
    let told = tokio::time::timeout(std::time::Duration::from_secs(5), geometry.next()).await;
    assert_eq!(told, Ok(Some(())));
}

#[tokio::test]
async fn a_device_that_does_not_fold_says_so() {
    let daemon = Daemon::new();
    let refused = daemon.refusal("getDeviceFold", &client(json!({}))).await;
    assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable);
    daemon.assert_idle();
}
