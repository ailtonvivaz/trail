//! What the controller reads and tells: orientation, geometry and the change signal.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use trail_base::{ContinuousRuntimeClock, TrailErrorCode};
use trail_device::{DeviceFoldChangeRequest, DeviceFoldDrive, DeviceFoldTarget, DevicePose};
use trail_runtime::{DevicePhysicalOrientation, DevicePosture, ScreenPixelSize};

use super::host_fold_device::{FakeConfig, FakeFoldDevice, angle};
use super::host_fold_rig::{POLL, observe, pose, rig, rig_with};
use crate::native::system_uptime;
use crate::*;

use DevicePhysicalOrientation::{LandscapeLeft, LandscapeRight, Portrait, PortraitUpsideDown};
use IosCoreDeviceDisplayRotation::{Rot0, Rot90, Rot180, Rot270};
use IosVirtualMachineOrientation as Sent;

#[tokio::test]
async fn a_stream_that_ended_between_calls_is_subscribed_again_by_the_next_read() {
    let rig = rig(angle(0.0));
    let mut signals = rig.controller.changes().await.unwrap();
    rig.ready().await;
    rig.device.drop_hinge_stream();
    let mut state = rig.read().await;
    while rig.device.subscriptions() < 4 {
        if signals.next().await.is_none() {
            break;
        }
        state = rig.read().await;
    }
    assert_eq!(state.pose(), Some(DevicePose::Closed));
    assert_eq!(rig.device.subscriptions(), 4);
    rig.controller.close();
}

#[tokio::test]
async fn a_stream_lost_during_a_change_fails_that_change_with_its_cause() {
    let rig = rig(FakeConfig { drops_streams_on_hinge: true, ..angle(0.0) });
    rig.ready().await;
    let request = DeviceFoldChangeRequest::new(pose(DevicePose::Book), None, 0).unwrap();
    let error = rig.run(rig.controller.change(request)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    rig.controller.close();
}

#[tokio::test]
async fn a_new_session_reads_the_orientation_from_the_lit_panel_rotation() {
    for (rotation, orientation) in
        [(Rot90, Portrait), (Rot0, LandscapeLeft), (Rot270, PortraitUpsideDown), (Rot180, LandscapeRight)]
    {
        let rig = rig(FakeConfig { rotation, ..angle(180.0) });
        let state = rig.ready().await;
        assert_eq!(state.orientation, Some(orientation), "{rotation:?}");
        assert_eq!(state.pose(), Some(DevicePose::Open));
        rig.controller.close();
    }
}

#[tokio::test]
async fn the_orientation_the_session_set_wins_over_an_interface_locked_by_the_app() {
    // The inner panel keeps reporting `rot90` (an app locked to its wide interface).
    let rig = rig(FakeConfig { rotation: Rot90, ..angle(0.0) });
    rig.ready().await;
    let state = rig.change_held(pose(DevicePose::Open), Some(LandscapeLeft), 0).await;
    assert_eq!(state.orientation, Some(LandscapeLeft));
    assert_eq!(state.pose(), Some(DevicePose::Open));
    assert_eq!(rig.read().await.pose(), Some(DevicePose::Open));
    rig.controller.close();
}

#[tokio::test]
async fn an_orientation_set_outside_trail_wins_read_from_the_motion_state() {
    let rig = rig(FakeConfig { rotation: Rot90, physical: Some(Portrait), ..angle(180.0) });
    let mut signals = rig.controller.changes().await.unwrap();
    assert_eq!(rig.ready().await.orientation, Some(Portrait));
    rig.device.turn_physically(LandscapeLeft);
    let state = rig.read_until_held(&mut signals, LandscapeLeft).await;
    assert_eq!(state.orientation, Some(LandscapeLeft));
    assert_eq!(state.pose(), Some(DevicePose::Open));
    rig.controller.close();
}

#[tokio::test]
async fn an_orientation_the_session_sets_wins_until_the_motion_state_confirms_it() {
    let config = FakeConfig { rotation: Rot90, physical: Some(Portrait), motion_follows: false, ..angle(0.0) };
    let rig = rig_with(config, |timing| timing.orientation_confirm = Duration::from_millis(200));
    rig.ready_held(Some(Portrait)).await;
    let state = rig.change(pose(DevicePose::Tent)).await;
    assert_eq!(state.orientation, Some(LandscapeLeft));
    assert_eq!(state.pose(), Some(DevicePose::Tent));
    // Never confirmed: past the deadline the reading wins again.
    rig.clock.virtual_clock.wait_for_pending_sleeps(1).await;
    rig.clock.virtual_clock.advance_by(300_000_000);
    assert_eq!(rig.read().await.orientation, Some(Portrait));
    // Confirmed: the reading and the set agree.
    let mut signals = rig.controller.changes().await.unwrap();
    rig.device.turn_physically(LandscapeLeft);
    let confirmed = rig.read_until_held(&mut signals, LandscapeLeft).await;
    assert_eq!(confirmed.orientation, Some(LandscapeLeft));
    rig.controller.close();
}

#[test]
fn each_panel_rotation_stands_for_one_device_orientation() {
    use IosFoldPanel::{Cover, Inner};
    for (rotation, panel, orientation) in [
        (Rot0, Cover, Portrait),
        (Rot90, Cover, LandscapeLeft),
        (Rot90, Inner, Portrait),
        (Rot0, Inner, LandscapeLeft),
        (Rot180, Cover, PortraitUpsideDown),
        (Rot270, Cover, LandscapeRight),
        (Rot270, Inner, PortraitUpsideDown),
        (Rot180, Inner, LandscapeRight),
    ] {
        assert_eq!(IosHostFoldController::device_orientation(rotation, panel), orientation);
    }
}

#[tokio::test]
async fn a_new_session_reads_the_tent_from_the_cover_rotation() {
    let rig = rig(FakeConfig { rotation: Rot90, ..angle(50.0) });
    let state = rig.ready().await;
    assert_eq!(state.posture, DevicePosture::Folded);
    assert_eq!(state.orientation, Some(LandscapeLeft));
    assert_eq!(state.pose(), Some(DevicePose::Tent));
    rig.controller.close();
}

#[tokio::test]
async fn the_lit_panel_geometry_joins_its_shape_with_the_reported_rotation() {
    for (degrees, rotation, screen, width, height, turns) in [
        (0.0, Rot0, 1, 1398, 2034, 0),
        (70.0, Rot90, 1, 2034, 1398, 1),
        (130.0, Rot90, 3, 2853, 2007, 1),
        (180.0, Rot0, 3, 2007, 2853, 0),
    ] {
        let rig = rig(FakeConfig { rotation, ..angle(degrees) });
        let geometry = rig.run(rig.controller.screen_geometry()).await.unwrap();
        let display = geometry.display.unwrap();
        assert_eq!(display.identifier, screen);
        assert_eq!(display.panel_count, 2);
        let posture = if screen == 1 { DevicePosture::Folded } else { DevicePosture::Unfolded };
        assert_eq!(display.posture, Some(posture));
        assert_eq!(display.content_rotation, turns);
        assert_eq!(geometry.pixel_size, Some(ScreenPixelSize::new(width, height).unwrap()));
        assert_eq!(geometry.viewport_in_screen_points.width, width as f64 / 3.0);
        assert_eq!(geometry.scale, 3.0);
        rig.controller.close();
    }
}

#[tokio::test]
async fn every_settled_change_of_panel_or_rotation_is_pushed_once_the_current_one_first() {
    let rig = rig(FakeConfig { rotation: Rot90, ..angle(130.0) });
    let (observer, mut geometries) = observe();
    rig.controller.observe_geometry(observer).await.unwrap();
    assert_eq!(geometries.recv().await.unwrap().display.unwrap().content_rotation, 1);

    rig.device.rotate(Rot0);
    assert_eq!(geometries.recv().await.unwrap().display.unwrap().content_rotation, 0);

    // The observer re-checks a moving panel once its settle window has passed: a sleep of its own,
    // so here every sleep is answered, not only the polls.
    let request = DeviceFoldChangeRequest::new(DeviceFoldTarget::Posture(DevicePosture::Folded), None, 0).unwrap();
    rig.answering(rig.controller.change(request), |sleep| {
        let clock = &rig.clock;
        async move {
            tokio::task::yield_now().await;
            clock.virtual_clock.advance_to(sleep.deadline);
        }
    })
    .await
    .unwrap();
    assert_eq!(geometries.recv().await.unwrap().display.unwrap().identifier, 1);
    // The same rotation again changes nothing: the next push is the marker rotation after it.
    rig.device.rotate(Rot0);
    rig.device.rotate(Rot90);
    let marker = geometries.recv().await.unwrap().display.unwrap();
    assert_eq!(marker.content_rotation, 1);
    assert_eq!(marker.identifier, 1);
    rig.controller.close();
}

#[tokio::test]
async fn the_first_geometry_read_waits_for_the_first_display_report() {
    // Right after boot: the hinge settles the cover before any display report arrives.
    let rig = rig(FakeConfig { reports_on_subscribe: false, ..angle(0.0) });
    let controller = rig.controller.clone();
    let read = tokio::spawn(async move { controller.screen_geometry().await });
    rig.clock.virtual_clock.wait_for_pending_sleeps(1).await;
    rig.device.publish_report();
    let geometry = rig.run(read).await.unwrap().unwrap();
    assert_eq!(geometry.display.unwrap().identifier, 1);
    rig.controller.close();
}

#[tokio::test]
async fn a_guest_that_never_reports_its_displays_fails_the_read_as_not_ready() {
    let rig = rig_with(FakeConfig { reports_on_subscribe: false, ..angle(0.0) }, |timing| {
        timing.read_settle_timeout = Duration::from_secs(10);
    });
    let error = rig.run(rig.controller.screen_geometry()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    rig.controller.close();
}

/// The device sends the physical orientation over a panel whose rotation reads landscape, so a read
/// that shows it has taken the motion state in too.
#[tokio::test]
async fn the_change_signal_follows_the_readings_and_the_session_changes_and_ends_on_close() {
    let rig = rig(FakeConfig { physical: Some(Portrait), ..angle(130.0) });
    rig.ready_held(Some(Portrait)).await;
    let mut signals = rig.controller.changes().await.unwrap();

    rig.device.rotate(Rot90);
    assert!(signals.next().await.is_some());
    rig.device.turn_physically(LandscapeLeft);
    assert!(signals.next().await.is_some());
    rig.controller.drive(DeviceFoldDrive::Hinge { degrees: 120.0 }).await.unwrap();
    assert!(signals.next().await.is_some());

    rig.controller.close();
    // Whatever the last change still had queued, the stream ends.
    while signals.next().await.is_some() {}
}

async fn eventually(condition: impl Fn() -> bool) {
    for _ in 0..400 {
        if condition() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(condition());
}

/// Runs on the real clock, on purpose. The claim is a negative one: a re-subscription's first
/// readings send no signal. The signal stream keeps only the newest pending value, so there is no
/// event to prove "nothing arrived", and the fake clock cannot give the scheduler the chance a real
/// wait does.
#[tokio::test]
async fn a_resubscription_is_not_a_change_and_repeated_stream_ends_back_off() {
    let device = FakeFoldDevice::new(
        ContinuousRuntimeClock::shared(),
        Arc::new(system_uptime),
        FakeConfig { rotation: Rot90, physical: Some(Portrait), ..angle(130.0) },
    );
    let controller = IosHostFoldController::with(
        device.clone(),
        IosFoldPanelLayout::IPHONE_DUO,
        IosLitPanelSettlePolicy { settle_seconds: 0.05, ..Default::default() },
        IosHostFoldTiming {
            read_settle_timeout: Duration::from_secs(1),
            poll: POLL,
            monitor_end_backoff: Duration::from_millis(300),
            ..Default::default()
        },
        Arc::new(system_uptime),
        ContinuousRuntimeClock::shared(),
    );
    let count = Arc::new(AtomicUsize::new(0));
    let mut changes = controller.changes().await.unwrap();
    let counted = count.clone();
    let _counting = trail_base::OwnedTask::spawn(async move {
        while changes.next().await.is_some() {
            counted.fetch_add(1, Ordering::SeqCst);
        }
    });
    let signals = || count.load(Ordering::SeqCst);
    let rest = |milliseconds| tokio::time::sleep(Duration::from_millis(milliseconds));
    controller.state().await.unwrap();
    rest(100).await;

    // The first end signals at once; the read it asks for subscribes again, and the current
    // readings that subscription sends first are not a change.
    let mut seen = signals();
    device.drop_streams(None);
    eventually(|| signals() > seen).await;
    rest(50).await;
    seen = signals();
    controller.state().await.unwrap();
    rest(100).await;
    assert_eq!(signals(), seen);

    // Ended again with no fresh reading in between: the signal waits the backoff.
    seen = signals();
    device.drop_streams(None);
    rest(100).await;
    assert_eq!(signals(), seen);
    eventually(|| signals() == seen + 1).await;

    // A fresh reading is a change again (and resets the backoff).
    controller.state().await.unwrap();
    rest(100).await;
    seen = signals();
    device.rotate(Rot0);
    eventually(|| signals() > seen).await;
    controller.close();
}

#[tokio::test]
async fn a_close_while_the_change_signal_is_opening_ends_that_signal() {
    let delay = Duration::from_millis(100);
    let rig = rig(FakeConfig { capabilities_delay: delay, ..angle(0.0) });
    let controller = rig.controller.clone();
    let opening = tokio::spawn(async move { controller.changes().await });
    rig.clock.virtual_clock.wait_for_pending_sleeps(1).await;
    rig.controller.close();
    rig.clock.virtual_clock.advance_by(delay.as_nanos() as u64);
    match opening.await.unwrap() {
        Ok(mut changes) => assert!(changes.next().await.is_none()),
        Err(error) => assert_eq!(error.code, TrailErrorCode::RunnerUnavailable),
    }
    // Nothing subscribed on the closed hardware.
    assert_eq!(rig.device.subscriptions(), 0);
}

#[tokio::test]
async fn a_device_without_a_hinge_has_no_change_signal() {
    let rig = rig(FakeConfig { has_hinge: false, ..angle(0.0) });
    assert!(rig.controller.changes().await.is_err());
    rig.controller.close();
}

#[test]
fn only_orientations_the_picker_knows_are_sent() {
    assert_eq!(IosHostFoldController::control_for(LandscapeLeft).unwrap(), Sent::LandscapeLeft);
    assert_eq!(IosHostFoldController::control_for(PortraitUpsideDown).unwrap(), Sent::PortraitUpsideDown);
    assert!(IosHostFoldController::control_for(DevicePhysicalOrientation::FaceUp).is_err());
}
