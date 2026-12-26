//! Host fold controller. Every wait of the controller (poll, sweep frame, backoff, settle
//! re-check) runs on a virtual clock. A test moves time in one of two ways: `run` answers the
//! controller's own poll and sweep-frame sleeps, or the test advances the clock itself where the
//! production code sleeps for longer (backoff, orientation confirm, capability query).

use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use trail_base::{TrailErrorCode, TrailErrorDetail};
use trail_device::{DeviceFoldChangeRequest, DeviceFoldDrive, DeviceFoldTarget, DevicePose};
use trail_runtime::DevicePhysicalOrientation;
use trail_runtime::{DevicePosture, ScreenPixelSize};

use super::host_fold_device::{FakeConfig, angle};
use super::host_fold_rig::{observe, pose, rig, rig_with};
use crate::*;

use DevicePhysicalOrientation::{LandscapeLeft, Portrait};
use IosCoreDeviceDisplayRotation::Rot90;
use IosVirtualMachineOrientation as Sent;

fn inner_native() -> ScreenPixelSize {
    ScreenPixelSize::new(2007, 2853).unwrap()
}

#[tokio::test]
async fn a_read_reports_the_settled_panel_the_angle_and_the_matching_pose() {
    let rig = rig(angle(0.0));
    let state = rig.ready().await;
    assert_eq!(state.posture, DevicePosture::Folded);
    assert_eq!(state.hinge_angle_degrees, Some(0.0));
    assert_eq!(state.display_identifier, 1);
    assert_eq!(state.panel_count, 2);
    assert_eq!(state.orientation, Some(Portrait));
    assert_eq!(state.pose(), Some(DevicePose::Closed));
    rig.controller.close();
    assert!(rig.device.is_closed());
}

#[tokio::test]
async fn a_pose_sweeps_the_hinge_sets_the_orientation_and_waits_for_its_panel() {
    let rig = rig(angle(0.0));
    rig.ready().await;
    let state = rig.change_held(pose(DevicePose::Laptop), None, 40).await;
    assert_eq!(state.posture, DevicePosture::Unfolded);
    assert_eq!(state.display_identifier, 3);
    assert_eq!(state.orientation, Some(LandscapeLeft));
    assert_eq!(state.pose(), Some(DevicePose::Laptop));
    let hinge = rig.device.hinge_writes();
    assert!(hinge.len() > 1, "a non-zero sweep plays intermediate angles");
    assert_eq!(hinge.last(), Some(&110.0));
    assert!(hinge.windows(2).all(|pair| pair[0] <= pair[1]));
    assert_eq!(rig.device.orientation_writes(), [Sent::LandscapeLeft]);
    rig.controller.close();
}

#[tokio::test]
async fn a_pose_held_another_way_keeps_that_orientation() {
    let rig = rig(angle(0.0));
    rig.ready().await;
    let state = rig.change_held(pose(DevicePose::Book), Some(LandscapeLeft), 0).await;
    assert_eq!(state.posture, DevicePosture::Unfolded);
    assert_eq!(state.orientation, Some(LandscapeLeft));
    assert_eq!(rig.device.hinge_writes().last(), Some(&130.0));
    assert_eq!(rig.device.orientation_writes().last(), Some(&Sent::LandscapeLeft));
    rig.controller.close();
}

#[tokio::test]
async fn a_tent_from_an_open_fold_closes_first() {
    let rig = rig(angle(130.0));
    rig.ready().await;
    let state = rig.change(pose(DevicePose::Tent)).await;
    assert_eq!(rig.device.hinge_writes(), [0.0, 50.0]);
    assert_eq!(state.posture, DevicePosture::Folded);
    assert_eq!(state.pose(), Some(DevicePose::Tent));
    assert_eq!(rig.device.orientation_writes(), [Sent::LandscapeLeft]);
    rig.controller.close();
}

#[tokio::test]
async fn a_tent_from_the_closed_fold_opens_straight_to_it() {
    let rig = rig(angle(0.0));
    rig.ready().await;
    let state = rig.change(pose(DevicePose::Tent)).await;
    assert_eq!(rig.device.hinge_writes(), [50.0]);
    assert_eq!(state.pose(), Some(DevicePose::Tent));
    rig.controller.close();
}

#[tokio::test]
async fn from_a_tent_the_inner_panel_is_reached_upright_and_through_the_closed_fold() {
    let rig = rig(angle(0.0));
    rig.ready().await;
    rig.change(pose(DevicePose::Tent)).await;
    let state = rig.change(pose(DevicePose::Laptop)).await;
    assert_eq!(rig.device.hinge_writes(), [50.0, 0.0, 110.0]);
    assert_eq!(rig.device.orientation_writes(), [Sent::LandscapeLeft, Sent::Portrait, Sent::LandscapeLeft]);
    assert_eq!(state.pose(), Some(DevicePose::Laptop));
    rig.controller.close();
}

#[tokio::test]
async fn open_from_a_tent_lights_the_inner_panel_upright_then_turns_back() {
    let rig = rig(angle(0.0));
    rig.ready().await;
    rig.change(pose(DevicePose::Tent)).await;
    let state = rig.change(pose(DevicePose::Open)).await;
    assert_eq!(rig.device.hinge_writes(), [50.0, 0.0, 180.0]);
    assert_eq!(rig.device.orientation_writes(), [Sent::LandscapeLeft, Sent::Portrait, Sent::LandscapeLeft]);
    assert_eq!(state.orientation, Some(LandscapeLeft));
    assert_eq!(state.pose(), Some(DevicePose::Open));
    rig.controller.close();
}

#[tokio::test]
async fn open_names_no_orientation_so_the_device_is_not_turned() {
    let rig = rig(angle(0.0));
    rig.ready().await;
    let state = rig.change(pose(DevicePose::Open)).await;
    assert!(rig.device.orientation_writes().is_empty());
    assert_eq!(state.pose(), Some(DevicePose::Open));
    rig.controller.close();
}

#[tokio::test]
async fn a_panel_that_never_lights_fails_with_a_typed_timeout() {
    let rig = rig_with(FakeConfig { inner_lights: false, ..angle(0.0) }, |timing| {
        timing.panel_settle_timeout = Duration::from_secs(1);
    });
    rig.ready().await;
    let request = DeviceFoldChangeRequest::new(pose(DevicePose::Book), None, 0).unwrap();
    let error = rig.run(rig.controller.change(request)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.details.contains(&TrailErrorDetail::new("expectedPanel", "inner")));
    rig.controller.close();
}

#[tokio::test]
async fn upright_opening_switches_geometry_as_soon_as_the_inner_panel_draws() {
    // Display.active stays on the cover (CoreDevice's multi-second lag).
    let rig = rig(FakeConfig { inner_lights: false, physical: Some(Portrait), ..angle(0.0) });
    let (observer, mut geometries) = observe();
    rig.controller.observe_geometry(observer).await.unwrap();
    assert_eq!(geometries.recv().await.unwrap().display.unwrap().identifier, 1);

    rig.controller.drive(DeviceFoldDrive::Hinge { degrees: 130.0 }).await.unwrap();
    rig.controller.observe_panel_drawn(inner_native(), None);
    assert_eq!(geometries.recv().await.unwrap().display.unwrap().identifier, 3);
    rig.controller.close();
}

#[tokio::test]
async fn held_sideways_an_inner_panel_draw_does_not_override_the_cover_report() {
    let rig = rig(FakeConfig { inner_lights: false, rotation: Rot90, physical: Some(LandscapeLeft), ..angle(70.0) });
    rig.ready_held(Some(LandscapeLeft)).await;

    rig.controller.drive(DeviceFoldDrive::Hinge { degrees: 110.0 }).await.unwrap();
    rig.controller.observe_panel_drawn(inner_native(), None);
    let state = rig.read().await;
    assert_eq!(state.display_identifier, 1);
    assert_eq!(state.posture, DevicePosture::Folded);
    rig.controller.close();
}

/// A slow slider drag keeps the fold moving past the read deadline; the read answers with the panel
/// the readings point at instead of failing. The test is the drag: each poll of the read moves the
/// hinge one degree and lets 15 ms pass, so the fold never rests until the deadline runs out.
#[tokio::test]
async fn a_read_during_a_drag_longer_than_the_deadline_reports_the_best_known_panel() {
    let rig = rig_with(angle(0.0), |timing| timing.read_settle_timeout = Duration::from_secs(20));
    rig.ready().await;
    let degrees = AtomicUsize::new(0);
    let state = rig
        .answering(rig.controller.state(), |sleep| {
            let degrees = &degrees;
            let rig = &rig;
            async move {
                if !sleep.is_poll() {
                    return;
                }
                tokio::task::yield_now().await;
                // Never reaches the inner panel's angle.
                let next = (degrees.load(Ordering::SeqCst) + 1) % 80;
                degrees.store(next, Ordering::SeqCst);
                rig.controller.drive(DeviceFoldDrive::Hinge { degrees: next as f64 }).await.unwrap();
                rig.clock.virtual_clock.advance_by(15_000_000);
            }
        })
        .await
        .unwrap();
    assert_eq!(state.display_identifier, 1);
    rig.controller.close();
}

#[tokio::test]
async fn a_hinge_never_reported_reaching_fails_with_a_typed_timeout() {
    let rig = rig_with(FakeConfig { hinge_follows: false, ..angle(0.0) }, |timing| {
        timing.hinge_reach_timeout = Duration::from_millis(300);
    });
    rig.ready().await;
    let target = DeviceFoldTarget::Posture(DevicePosture::Unfolded);
    let request = DeviceFoldChangeRequest::new(target, None, 0).unwrap();
    let error = rig.run(rig.controller.change(request)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.details.contains(&TrailErrorDetail::new("targetDegrees", "180.0")));
    rig.controller.close();
}

#[tokio::test]
async fn a_device_without_a_hinge_refuses_reads_before_subscribing() {
    let rig = rig(FakeConfig { has_hinge: false, ..angle(0.0) });
    let error = rig.controller.state().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.details, [TrailErrorDetail::new("capability", "fold")]);
    assert_eq!(rig.device.subscriptions(), 0);
    rig.controller.close();
}
