//! Shapes and ids measured on a Pixel 9 Pro Fold AVD (`pixel_9_pro_fold`, API 36).

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android::single_display;
use trail_android_control::{AndroidEmulatorFoldControlling, AndroidEmulatorPosture, AndroidEmulatorRotation};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, ThrowingEventSender, ThrowingEventStream, TrailError, TrailErrorCode,
    TrailResult, throwing_event_stream,
};
use trail_device::{
    DeviceFoldChangeRequest, DeviceFoldConnection, DeviceFoldDrive, DeviceFoldTarget, DeviceOrientationConnection,
    DevicePose,
};
use trail_runtime::{
    DevicePhysicalOrientation, DevicePosture, DeviceSessionConnection, ScreenGeometry, ScreenOutputConnection,
    ScreenPixelSize, ScreenRect,
};

use super::*;
use crate::test_support::{AutoAdvancingClock, NoStreamHub, session_cleanup};
use crate::{AndroidEmulatorSessionConnection, AndroidEmulatorSessionConnectionParts};

const INNER_ID: u64 = 4_619_827_259_835_644_672;
const COVER_ID: u64 = 4_619_827_551_948_147_201;

fn pixel_size(width: i64, height: i64) -> ScreenPixelSize {
    ScreenPixelSize::new(width, height).unwrap()
}

fn fold_request(
    target: DeviceFoldTarget,
    orientation: Option<DevicePhysicalOrientation>,
    sweep_milliseconds: u64,
) -> DeviceFoldChangeRequest {
    DeviceFoldChangeRequest::new(target, orientation, sweep_milliseconds).unwrap()
}

fn has_reason(error: &TrailError, reason: &str) -> bool {
    error.detail_value("reason") == Some(reason)
}

mod fixtures {
    use super::*;

    pub(super) fn layout() -> AndroidFoldPanelLayout {
        AndroidFoldPanelLayout::new(
            AndroidBuiltInPanel { physical_id: INNER_ID, port: 0, native_pixel_size: pixel_size(2076, 2152) },
            AndroidBuiltInPanel { physical_id: COVER_ID, port: 1, native_pixel_size: pixel_size(1080, 2424) },
        )
    }

    pub(super) fn guest_output(lit: AndroidFoldPanel, rotation: i64, state: (i64, &str)) -> String {
        [
            format!(
                "Committed state: DeviceState{{identifier={}, name='{}', app_accessible=true, cancel_when_requester_not_on_top=false}}",
                state.0, state.1
            ),
            AndroidADBFoldGuestReader::SEPARATOR.to_owned(),
            dumpsys(lit, rotation),
        ]
        .join("\n")
    }

    /// Trimmed from the real `dumpsys display` of that AVD.
    pub(super) fn dumpsys(lit: AndroidFoldPanel, rotation: i64) -> String {
        let cover = lit == AndroidFoldPanel::Cover;
        let lit_id = if cover { COVER_ID } else { INNER_ID };
        let off_id = if cover { INNER_ID } else { COVER_ID };
        let lit_port = if cover { 1 } else { 0 };
        let native = if cover { (1080, 2424) } else { (2076, 2152) };
        let real = if rotation % 2 == 1 { (native.1, native.0) } else { native };
        let on = |is_on: bool| if is_on { "ON" } else { "OFF" };
        [
            "Display Devices: size=2".to_owned(),
            "-----------------------".to_owned(),
            format!(
                "  DisplayDeviceInfo{{\"Built-in Screen\": uniqueId=\"local:{INNER_ID}\", 2076 x 2152, modeId 1, renderFrameRate 60.000004, density 390, 390.0 x 390.0 dpi, cutout DisplayCutout{{insets=Rect(0, 136 - 0, 0) cutoutPathParserInfo={{CutoutPathParserInfo{{displayWidth=2076 displayHeight=2152 rotation={{0}} scale={{1.0}}}}}}}}, touch INTERNAL, rotation 0, type INTERNAL, address {{port=0, model=0x401cec6a7a2b7b}}, deviceProductInfo DeviceProductInfo{{name=EMU_display_0}}}}"
            ),
            format!("    mUniqueId=local:{INNER_ID}"),
            format!("    mState={}", on(!cover)),
            format!(
                "  DisplayDeviceInfo{{\"Built-in Screen\": uniqueId=\"local:{COVER_ID}\", 1080 x 2424, modeId 2, renderFrameRate 53.333332, density 390, 390.0 x 390.0 dpi, touch INTERNAL, rotation 0, type INTERNAL, address {{port=1, model=0x401cecae7d6e8a}}, deviceProductInfo DeviceProductInfo{{name=EMU_display_1}}}}"
            ),
            format!("    mUniqueId=local:{COVER_ID}"),
            format!("    mState={}", on(cover)),
            format!("  mDeviceState={}", if cover { 0 } else { 2 }),
            "  Logical Displays: size=2".to_owned(),
            "  Display 0:".to_owned(),
            "    mDisplayId=0".to_owned(),
            format!("    mPrimaryDisplayDevice=Built-in Screen(local:{lit_id})"),
            "    mIsEnabled=true".to_owned(),
            format!(
                "    mBaseDisplayInfo=DisplayInfo{{\"Built-in Screen\", displayId 0, displayGroupId 0, FLAG_SECURE, real {} x {}, largest app {} x {}, rotation 0, state ON, type INTERNAL, uniqueId \"local:{lit_id}\", address {{port={lit_port}}}}}",
                native.0, native.1, native.0, native.1
            ),
            format!(
                "    mOverrideDisplayInfo=DisplayInfo{{\"Built-in Screen\", displayId 0, displayGroupId 0, FLAG_SECURE, real {} x {}, largest app 2424 x 2424, rotation {rotation}, state ON, density 390 (390.0 x 390.0) dpi, type INTERNAL, uniqueId \"local:{lit_id}\", address {{port={lit_port}}}}}",
                real.0, real.1
            ),
            "  Display 3:".to_owned(),
            "    mDisplayId=3".to_owned(),
            format!("    mPrimaryDisplayDevice=Built-in Screen(local:{off_id})"),
            "    mIsEnabled=false".to_owned(),
            "    mBaseDisplayInfo=DisplayInfo{\"Built-in Screen\", displayId 3, real 2076 x 2152, rotation 0, state OFF, type INTERNAL}".to_owned(),
            "    mOverrideDisplayInfo=null".to_owned(),
        ]
        .join("\n")
    }

    pub(super) const SINGLE_DISPLAY: &str = concat!(
        "Display Devices: size=1\n",
        "  DisplayDeviceInfo{\"Built-in Screen\": uniqueId=\"local:4619827259835644672\", 1768 x 2208, modeId 1, density 420, touch INTERNAL, rotation 0, type INTERNAL, address {port=0, model=0x401cec6a7a2b7b}}\n",
        "  Display 0:\n",
        "    mPrimaryDisplayDevice=Built-in Screen(local:4619827259835644672)\n",
        "    mOverrideDisplayInfo=DisplayInfo{\"Built-in Screen\", displayId 0, real 1768 x 2208, rotation 0, state ON, density 420 (420.0 x 420.0) dpi}",
    );
}

// Android foldable displays (dumpsys parsing)

/// Two built-in panels, the lit one behind display 0 and its rotation.
#[test]
fn parses_folded_snapshot() {
    let snapshot = AndroidDisplaySnapshot::parse(&fixtures::dumpsys(AndroidFoldPanel::Cover, 0));
    assert_eq!(snapshot.built_in_panels.len(), 2);
    assert!(snapshot.built_in_panels.contains(&AndroidBuiltInPanel {
        physical_id: INNER_ID,
        port: 0,
        native_pixel_size: pixel_size(2076, 2152),
    }));
    assert!(snapshot.built_in_panels.contains(&AndroidBuiltInPanel {
        physical_id: COVER_ID,
        port: 1,
        native_pixel_size: pixel_size(1080, 2424),
    }));
    let default_display = snapshot.default_display.unwrap();
    assert_eq!(default_display.physical_id, COVER_ID);
    assert_eq!(default_display.rotation, 0);
    assert_eq!(default_display.real_pixel_size, pixel_size(1080, 2424));
    assert_eq!(snapshot.display_manager_device_state, Some(0));

    let layout = AndroidFoldPanelLayout::from_snapshot(&snapshot).unwrap();
    assert_eq!(layout.cover.physical_id, COVER_ID);
    assert_eq!(layout.inner.physical_id, INNER_ID);
    assert_eq!(layout.panel(COVER_ID), Some(AndroidFoldPanel::Cover));
    assert_eq!(layout.panel(3), None, "A logical id is never a panel identity.");
}

/// The window manager's override wins: an opened, turned inner panel.
#[test]
fn parses_turned_inner() {
    let snapshot = AndroidDisplaySnapshot::parse(&fixtures::dumpsys(AndroidFoldPanel::Inner, 1));
    let default_display = snapshot.default_display.unwrap();
    assert_eq!(default_display.physical_id, INNER_ID);
    assert_eq!(default_display.rotation, 1);
    assert_eq!(default_display.real_pixel_size.width, 2152);
}

/// A phone or a host-cropped generic foldable profile has no fold layout.
#[test]
fn single_display_has_no_layout() {
    let snapshot = AndroidDisplaySnapshot::parse(fixtures::SINGLE_DISPLAY);
    assert_eq!(snapshot.built_in_panels.len(), 1);
    assert_eq!(AndroidFoldPanelLayout::from_snapshot(&snapshot), None);
}

/// The committed device state, and both reads split from one shell round trip.
#[test]
fn parses_committed_state() {
    let output = fixtures::guest_output(AndroidFoldPanel::Cover, 0, (0, "CLOSED"));
    let reading = AndroidADBFoldGuestReader::reading(&output);
    assert_eq!(reading.committed_state, Some(AndroidCommittedDeviceState { identifier: 0, name: "CLOSED".to_owned() }));
    assert_eq!(reading.snapshot.default_display.map(|display| display.physical_id), Some(COVER_ID));
    assert_eq!(AndroidCommittedDeviceState::parse("cmd: Can't find service: device_state"), None);
}

/// The lit panel's display: HWC port identity, native buffer and upright quarter turns.
#[test]
fn display_for_panel() {
    let layout = fixtures::layout();
    let folded = layout.display(AndroidFoldPanel::Cover, 0).unwrap();
    assert_eq!(folded.identifier, 1);
    assert_eq!(folded.panel_count, 2);
    assert_eq!(folded.posture, Some(DevicePosture::Folded));
    assert_eq!(folded.content_rotation, 0);
    // ROTATION_90 draws the interface a quarter turn clockwise on the panel.
    assert_eq!(single_display::content_rotation(1), 3);
    assert_eq!(single_display::content_rotation(2), 2);
    assert_eq!(single_display::content_rotation(3), 1);
    let turned = layout.display(AndroidFoldPanel::Inner, 1).unwrap();
    assert_eq!(turned.identifier, 0);
    assert_eq!(turned.posture, Some(DevicePosture::Unfolded));
    assert_eq!(turned.content_rotation, 3);
    // The geometry contract accepts the turned inner panel's upright pixels.
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 2152.0 / 2.4375, 2076.0 / 2.4375).unwrap(),
        Some(pixel_size(2152, 2076)),
        2.4375,
        None,
        Some(turned),
        None,
    )
    .unwrap();
}

/// Poses Android can hold: the cover lights only near closed, so tent is unreachable.
#[test]
fn pose_reachability() {
    let ranges = AndroidFoldHingeRanges::default();
    assert!(!ranges.reaches(DevicePose::Tent));
    for pose in DevicePose::ALL.iter().copied().filter(|pose| *pose != DevicePose::Tent) {
        assert!(ranges.reaches(pose), "{}", pose.as_str());
    }
    assert_eq!(ranges.expected_panel(0.0), Some(AndroidFoldPanel::Cover));
    assert_eq!(ranges.expected_panel(32.0), None, "Hysteresis band: either panel.");
    assert_eq!(ranges.expected_panel(110.0), Some(AndroidFoldPanel::Inner));
}

/// The model rotation names the held orientation; tilted out of plane it says nothing.
#[test]
fn model_rotation_orientation() {
    let held = |x, y, z| DevicePhysicalOrientation::android_emulator(x, y, z);
    assert_eq!(held(-0.0, 0.0, 0.0), Some(DevicePhysicalOrientation::Portrait));
    assert_eq!(held(0.0, 0.0, 90.0), Some(DevicePhysicalOrientation::LandscapeLeft));
    assert_eq!(held(0.0, 0.0, 270.0), Some(DevicePhysicalOrientation::LandscapeRight));
    assert_eq!(held(0.0, 0.0, -90.0), Some(DevicePhysicalOrientation::LandscapeRight));
    assert_eq!(held(0.0, 0.0, 180.0), Some(DevicePhysicalOrientation::PortraitUpsideDown));
    assert_eq!(held(0.0, 0.0, 450.0), Some(DevicePhysicalOrientation::LandscapeLeft));
    assert_eq!(held(-90.0, 0.0, 0.0), None);
    for orientation in [
        DevicePhysicalOrientation::Portrait,
        DevicePhysicalOrientation::LandscapeLeft,
        DevicePhysicalOrientation::LandscapeRight,
        DevicePhysicalOrientation::PortraitUpsideDown,
    ] {
        let z = orientation.android_emulator_z_degrees().unwrap();
        assert_eq!(held(0.0, 0.0, z), Some(orientation));
    }
}

// Android host fold controller (Emulator model + guest)

fn timing() -> AndroidHostFoldTiming {
    AndroidHostFoldTiming {
        panel_settle_timeout_nanoseconds: 300_000_000,
        poll_nanoseconds: 5_000_000,
        sweep_frame_nanoseconds: 5_000_000,
        hinge_reach_tolerance_degrees: 0.5,
        divergence_confirm_seconds: 0.05,
    }
}

fn controller_with(
    device: &Arc<FakeFoldableEmulator>,
    control: AndroidFoldControlFactory,
) -> Arc<AndroidHostFoldController> {
    Arc::new(AndroidHostFoldController::with(
        fixtures::layout(),
        "emulator-5560",
        device.clone(),
        control,
        AndroidFoldHingeRanges::default(),
        timing(),
        Arc::new(AutoAdvancingClock::default()),
    ))
}

fn controller(device: &Arc<FakeFoldableEmulator>) -> Arc<AndroidHostFoldController> {
    let control = device.clone();
    controller_with(device, Arc::new(move || Ok(control.clone() as Arc<dyn AndroidEmulatorFoldControlling>)))
}

fn geometry(width: i64, height: i64, orientation: Option<DevicePhysicalOrientation>) -> ScreenGeometry {
    let scale = 2.4375;
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width as f64 / scale, height as f64 / scale).unwrap(),
        Some(pixel_size(width, height)),
        scale,
        orientation,
        None,
        None,
    )
    .unwrap()
}

fn rotation(z: f64) -> AndroidEmulatorRotation {
    AndroidEmulatorRotation { x: 0.0, y: 0.0, z }
}

/// Polls `condition` while other tasks run, then requires it.
async fn eventually(condition: impl Fn() -> bool) {
    for _ in 0..20_000 {
        if condition() {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert!(condition());
}

/// A read: the guest's lit panel, the model's exact hinge and rotation, the matching pose.
#[tokio::test]
async fn reads_closed() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let controller = controller(&device);
    let state = controller.state().await.unwrap();
    assert_eq!(state.posture, DevicePosture::Folded);
    assert_eq!(state.hinge_angle_degrees, Some(0.0));
    assert_eq!(state.display_identifier, 1);
    assert_eq!(state.panel_count, 2);
    assert_eq!(state.orientation, Some(DevicePhysicalOrientation::Portrait));
    assert_eq!(state.pose(), Some(DevicePose::Closed));
    assert!(controller.is_host_capture_trusted());
    controller.close().await;
    assert!(controller.state().await.is_err());
}

/// A pose sweeps the hinge ease-out, waits for the inner panel and turns the device.
#[tokio::test]
async fn poses_laptop() {
    let device = FakeFoldableEmulator::new(0.0, 2, false);
    let controller = controller(&device);
    let state = controller.change(fold_request(DeviceFoldTarget::Pose(DevicePose::Laptop), None, 60)).await.unwrap();
    assert_eq!(state.posture, DevicePosture::Unfolded);
    assert_eq!(state.display_identifier, 0);
    assert_eq!(state.hinge_angle_degrees, Some(110.0));
    assert_eq!(state.orientation, Some(DevicePhysicalOrientation::LandscapeLeft));
    assert_eq!(state.pose(), Some(DevicePose::Laptop));
    let hinge = device.hinge_writes();
    assert!(hinge.len() > 1, "A non-zero sweep plays intermediate angles.");
    assert_eq!(hinge.last(), Some(&110.0));
    assert!(hinge.windows(2).all(|pair| pair[0] <= pair[1]));
    assert_eq!(device.rotation_writes(), vec![rotation(90.0)]);
    controller.close().await;
}

/// Open leaves the device held as it is; an orientation asked for turns it.
#[tokio::test]
async fn open_keeps_holding() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let controller = controller(&device);
    let open = controller.change(fold_request(DeviceFoldTarget::Pose(DevicePose::Open), None, 0)).await.unwrap();
    assert_eq!(open.pose(), Some(DevicePose::Open));
    assert!(device.rotation_writes().is_empty(), "Open names no orientation of its own.");
    let tall = controller
        .change(fold_request(
            DeviceFoldTarget::Pose(DevicePose::Open),
            Some(DevicePhysicalOrientation::LandscapeLeft),
            0,
        ))
        .await
        .unwrap();
    assert_eq!(tall.pose(), Some(DevicePose::Open));
    assert_eq!(tall.orientation, Some(DevicePhysicalOrientation::LandscapeLeft));
    assert_eq!(device.rotation_writes(), vec![rotation(90.0)]);
    controller.close().await;
}

/// Folding from open lights the cover; no sweep sends the target at once.
#[tokio::test]
async fn folds_closed() {
    let device = FakeFoldableEmulator::new(180.0, 0, false);
    let controller = controller(&device);
    let state =
        controller.change(fold_request(DeviceFoldTarget::Posture(DevicePosture::Folded), None, 0)).await.unwrap();
    assert_eq!(state.posture, DevicePosture::Folded);
    assert_eq!(device.hinge_writes(), vec![0.0]);
    assert!(device.rotation_writes().is_empty(), "A posture leaves the orientation as it is.");
    controller.close().await;
}

/// Tent is refused before the hinge moves: Android never lights the cover half open.
#[tokio::test]
async fn tent_unreachable() {
    let device = FakeFoldableEmulator::new(180.0, 0, false);
    let controller = controller(&device);
    let error = controller.change(fold_request(DeviceFoldTarget::Pose(DevicePose::Tent), None, 0)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(has_reason(&error, "pose_unreachable"));
    assert!(device.hinge_writes().is_empty());
    controller.close().await;
}

/// The fold state offers only the poses the Pixel Fold reaches: no tent.
#[tokio::test]
async fn supported_poses_leave_out_tent() {
    let device = FakeFoldableEmulator::new(180.0, 0, false);
    let controller = controller(&device);
    let state = controller.state().await.unwrap();
    assert_eq!(state.supported_poses, vec![DevicePose::Closed, DevicePose::Laptop, DevicePose::Book, DevicePose::Open]);
    controller.close().await;
}

/// A panel that never lights fails timeout, as on iOS.
#[tokio::test]
async fn panel_never_lights() {
    let device = FakeFoldableEmulator::new(0.0, 0, true);
    let controller = controller(&device);
    let error =
        controller.change(fold_request(DeviceFoldTarget::Posture(DevicePosture::Unfolded), None, 0)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Timeout);
    controller.close().await;
}

/// A guest held in another device state is a divergence: host capture untrusted, fold refused.
#[tokio::test]
async fn divergence() {
    let device = FakeFoldableEmulator::new(180.0, 0, false);
    device.override_lit_panel(Some((AndroidFoldPanel::Cover, (0, "CLOSED"))));
    let controller = controller(&device);
    let state = controller.state().await.unwrap();
    assert_eq!(state.posture, DevicePosture::Folded, "The guest's lit panel is the authority for the posture.");
    assert_eq!(state.hinge_angle_degrees, Some(180.0));
    assert!(!controller.is_host_capture_trusted());
    let AndroidFoldConsistency::Diverged(divergence) = controller.consistency() else {
        panic!("Expected a divergence");
    };
    assert_eq!(divergence.committed_state.map(|state| state.name), Some("CLOSED".to_owned()));
    assert_eq!(divergence.expected_panel, AndroidFoldPanel::Inner);

    let error =
        controller.change(fold_request(DeviceFoldTarget::Posture(DevicePosture::Unfolded), None, 0)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(has_reason(&error, "guest_device_state_diverged"));
    assert!(device.hinge_writes().is_empty());

    device.override_lit_panel(None);
    controller.state().await.unwrap();
    assert!(controller.is_host_capture_trusted(), "A guest back in step is trusted again.");
    controller.close().await;
}

/// Geometry carries the lit panel's display, cached until the size or a change says otherwise.
#[tokio::test]
async fn decorates_geometry() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let controller = controller(&device);
    let folded = controller.decorate(geometry(1080, 2424, None)).await.unwrap();
    let display = folded.display.unwrap();
    assert_eq!(display.identifier, 1);
    assert_eq!(display.posture, Some(DevicePosture::Folded));
    assert_eq!(display.content_rotation, 0);
    assert_eq!(folded.device_physical_orientation, Some(DevicePhysicalOrientation::Portrait));
    controller.decorate(geometry(1080, 2424, None)).await.unwrap();
    assert_eq!(device.guest_reads(), 1, "The same size reuses the display read.");

    controller
        .change(fold_request(
            DeviceFoldTarget::Pose(DevicePose::Open),
            Some(DevicePhysicalOrientation::LandscapeLeft),
            0,
        ))
        .await
        .unwrap();
    let reads = device.guest_reads();
    let open = controller.decorate(geometry(2152, 2076, None)).await.unwrap();
    assert_eq!(device.guest_reads(), reads + 1);
    let display = open.display.unwrap();
    assert_eq!(display.identifier, 0);
    assert_eq!(display.posture, Some(DevicePosture::Unfolded));
    assert_eq!(display.content_rotation, 3);
    assert_eq!(open.device_physical_orientation, Some(DevicePhysicalOrientation::LandscapeLeft));
    controller.close().await;
}

/// A geometry the guest no longer shows is a retryable lit-panel change, not a wrong display.
#[tokio::test]
async fn decorate_mismatch_is_retryable() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let controller = controller(&device);
    let error = controller.decorate(geometry(2076, 2152, None)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.retryable);
    controller.close().await;
}

/// Without the Emulator control (not started by Trail) geometry still names the panel.
#[tokio::test]
async fn no_control_endpoint() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let attempts = Arc::new(AtomicUsize::new(0));
    let controller = controller_with(&device, {
        let attempts = attempts.clone();
        Arc::new(move || {
            attempts.fetch_add(1, Ordering::SeqCst);
            Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "no token"))
        })
    });
    let geometry = controller.decorate(geometry(1080, 2424, Some(DevicePhysicalOrientation::Portrait))).await.unwrap();
    assert_eq!(geometry.display.and_then(|display| display.posture), Some(DevicePosture::Folded));
    assert_eq!(
        geometry.device_physical_orientation,
        Some(DevicePhysicalOrientation::Portrait),
        "The Runner's reading stands."
    );
    let error = controller.state().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(attempts.load(Ordering::SeqCst), 1, "A missing token is not retried per read.");
    controller.close().await;
}

/// Turning a foldable goes through the model rotation its poses hold.
#[tokio::test]
async fn sets_orientation() {
    let device = FakeFoldableEmulator::new(180.0, 0, false);
    let controller = controller(&device);
    controller.set_orientation(DevicePhysicalOrientation::LandscapeRight).await.unwrap();
    assert_eq!(device.rotation_writes(), vec![rotation(-90.0)]);
    assert_eq!(controller.state().await.unwrap().orientation, Some(DevicePhysicalOrientation::LandscapeRight));
    controller.close().await;
}

/// The change signal: posture notifications after the first, and every change this Session makes.
#[tokio::test]
async fn change_signal() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let controller = controller(&device);
    let count = Arc::new(AtomicUsize::new(0));
    let finished = Arc::new(AtomicBool::new(false));
    let mut changes = controller.changes().unwrap();
    let counting = tokio::spawn({
        let (count, finished) = (count.clone(), finished.clone());
        async move {
            while changes.next().await.is_some() {
                count.fetch_add(1, Ordering::SeqCst);
            }
            finished.store(true, Ordering::SeqCst);
        }
    });
    let signals = || count.load(Ordering::SeqCst);
    eventually(|| device.posture_subscriptions() == 1).await;
    // The posture sent on subscription is the current state, not a change.
    for _ in 0..1_000 {
        tokio::task::yield_now().await;
    }
    assert_eq!(signals(), 0);

    device.move_hinge_outside(90.0);
    eventually(|| signals() >= 1).await;

    let before_drive = signals();
    controller.drive(DeviceFoldDrive::Hinge { degrees: 100.0 }).await.unwrap();
    eventually(|| signals() > before_drive).await;

    let before_turn = signals();
    controller.set_orientation(DevicePhysicalOrientation::LandscapeLeft).await.unwrap();
    eventually(|| signals() > before_turn).await;

    let before_change = signals();
    controller.change(fold_request(DeviceFoldTarget::Posture(DevicePosture::Folded), None, 0)).await.unwrap();
    eventually(|| signals() > before_change).await;

    controller.close().await;
    eventually(|| finished.load(Ordering::SeqCst)).await;
    counting.await.unwrap();
}

/// Without the Emulator model there is no change signal.
#[tokio::test]
async fn change_signal_needs_model() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let controller = controller_with(
        &device,
        Arc::new(|| Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "No gRPC token for this Emulator."))),
    );
    assert!(controller.changes().is_err());
    controller.close().await;
}

/// A hinge drive is applied at once without waiting for a panel.
#[tokio::test]
async fn drives_hinge() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let controller = controller(&device);
    controller.drive(DeviceFoldDrive::Hinge { degrees: 75.0 }).await.unwrap();
    assert_eq!(device.hinge_writes(), vec![75.0]);
    assert_eq!(device.guest_reads(), 0);
    controller.close().await;
}

struct FakeState {
    angle: f64,
    rotation: AndroidEmulatorRotation,
    lit: AndroidFoldPanel,
    lag_remaining: usize,
    override_panel: Option<(AndroidFoldPanel, (i64, &'static str))>,
    hinge_writes: Vec<f64>,
    rotation_writes: Vec<AndroidEmulatorRotation>,
    guest_reads: usize,
    posture_streams: Vec<ThrowingEventSender<Option<AndroidEmulatorPosture>, TrailError>>,
}

/// An Emulator model and its guest: the guest lights the cover below 30° and the inner panel
/// above 35° (hysteresis), turns its interface with the model's z rotation, and can lag a few
/// reads behind the model, be frozen, or be held in another device state.
struct FakeFoldableEmulator {
    state: Mutex<FakeState>,
    guest_lag_reads: usize,
    guest_frozen: bool,
}

impl FakeFoldableEmulator {
    fn new(angle: f64, guest_lag_reads: usize, guest_frozen: bool) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(FakeState {
                angle,
                rotation: rotation(0.0),
                lit: if angle < 30.0 { AndroidFoldPanel::Cover } else { AndroidFoldPanel::Inner },
                lag_remaining: 0,
                override_panel: None,
                hinge_writes: Vec::new(),
                rotation_writes: Vec::new(),
                guest_reads: 0,
                posture_streams: Vec::new(),
            }),
            guest_lag_reads,
            guest_frozen,
        })
    }

    fn hinge_writes(&self) -> Vec<f64> {
        self.state.lock().unwrap().hinge_writes.clone()
    }

    fn rotation_writes(&self) -> Vec<AndroidEmulatorRotation> {
        self.state.lock().unwrap().rotation_writes.clone()
    }

    fn guest_reads(&self) -> usize {
        self.state.lock().unwrap().guest_reads
    }

    fn override_lit_panel(&self, value: Option<(AndroidFoldPanel, (i64, &'static str))>) {
        self.state.lock().unwrap().override_panel = value;
    }

    /// The hinge moved outside Trail (the Emulator's own window): the model notifies the posture.
    fn move_hinge_outside(&self, degrees: f64) {
        let streams = {
            let mut state = self.state.lock().unwrap();
            state.angle = degrees;
            state.posture_streams.clone()
        };
        for stream in streams {
            stream.send(Some(Self::posture_at(degrees)));
        }
    }

    fn posture_subscriptions(&self) -> usize {
        self.state.lock().unwrap().posture_streams.len()
    }

    fn posture_at(angle: f64) -> AndroidEmulatorPosture {
        if angle < 30.0 {
            AndroidEmulatorPosture::Closed
        } else if angle < 150.0 {
            AndroidEmulatorPosture::HalfOpened
        } else {
            AndroidEmulatorPosture::Opened
        }
    }
}

#[async_trait]
impl AndroidEmulatorFoldControlling for FakeFoldableEmulator {
    async fn hinge_angle(&self) -> TrailResult<f64> {
        Ok(self.state.lock().unwrap().angle)
    }

    async fn set_hinge_angle(&self, degrees: f64) -> TrailResult<()> {
        let mut state = self.state.lock().unwrap();
        state.angle = degrees;
        state.hinge_writes.push(degrees);
        state.lag_remaining = self.guest_lag_reads;
        Ok(())
    }

    async fn posture(&self) -> TrailResult<Option<AndroidEmulatorPosture>> {
        Ok(Some(Self::posture_at(self.state.lock().unwrap().angle)))
    }

    async fn set_posture(&self, _posture: AndroidEmulatorPosture) -> TrailResult<()> {
        panic!("The controller moves the hinge, never the posture.");
    }

    async fn rotation(&self) -> TrailResult<AndroidEmulatorRotation> {
        Ok(self.state.lock().unwrap().rotation)
    }

    async fn set_rotation(&self, rotation: AndroidEmulatorRotation) -> TrailResult<()> {
        let mut state = self.state.lock().unwrap();
        state.rotation = rotation;
        state.rotation_writes.push(rotation);
        Ok(())
    }

    /// The current posture on subscription, then each hinge move outside Trail (the Emulator's
    /// `streamNotification`).
    fn posture_changes(&self) -> ThrowingEventStream<Option<AndroidEmulatorPosture>, TrailError> {
        let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
        let angle = {
            let mut state = self.state.lock().unwrap();
            state.posture_streams.push(sender.clone());
            state.angle
        };
        sender.send(Some(Self::posture_at(angle)));
        stream
    }
}

#[async_trait]
impl AndroidFoldGuestReader for FakeFoldableEmulator {
    async fn read(&self) -> TrailResult<AndroidFoldGuestReading> {
        let (lit, rotation, committed) = {
            let mut state = self.state.lock().unwrap();
            state.guest_reads += 1;
            if !self.guest_frozen {
                if state.lag_remaining > 0 {
                    state.lag_remaining -= 1;
                } else if state.angle < 30.0 {
                    state.lit = AndroidFoldPanel::Cover;
                } else if state.angle > 35.0 {
                    state.lit = AndroidFoldPanel::Inner;
                }
            }
            if let Some((panel, committed)) = state.override_panel {
                (panel, 0, committed)
            } else {
                let z = state.rotation.z.round() as i64;
                let rotation = if state.lit == AndroidFoldPanel::Cover { 0 } else { ((z / 90) % 4 + 4) % 4 };
                let committed = if state.angle < 30.0 {
                    (0, "CLOSED")
                } else if state.angle < 150.0 {
                    (1, "HALF_OPENED")
                } else {
                    (2, "OPENED")
                };
                (state.lit, rotation, committed)
            }
        };
        Ok(AndroidADBFoldGuestReader::reading(&fixtures::guest_output(lit, rotation, committed)))
    }
}

// Android Session fold capability

fn session_connection(
    executor: Arc<FoldSessionADBExecutor>,
    fold: Option<Arc<AndroidHostFoldController>>,
) -> Arc<AndroidEmulatorSessionConnection> {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Trail_Fold_Study").unwrap();
    let mut parts = AndroidEmulatorSessionConnectionParts::new(
        None,
        session_cleanup(&device_id, executor.clone()),
        "adb",
        "emulator-5560",
        1_000_000_000,
        executor,
        Arc::new(FakeRuntimeClock::new(0)),
    );
    parts.stream_hub = Some(Arc::new(NoStreamHub::default()));
    parts.fold = fold;
    AndroidEmulatorSessionConnection::new(parts)
}

/// A foldable Session's geometry names the lit panel, folds and turns through the model, and
/// closes it.
#[tokio::test]
async fn foldable_session() {
    let device = FakeFoldableEmulator::new(0.0, 0, false);
    let controller = controller(&device);
    let connection = session_connection(
        FoldSessionADBExecutor::new(fixtures::dumpsys(AndroidFoldPanel::Cover, 0), 0),
        Some(controller.clone()),
    );
    let geometry = ScreenOutputConnection::screen_geometry(connection.as_ref()).await.unwrap();
    assert_eq!(geometry.display.map(|display| display.identifier), Some(1));
    assert_eq!(geometry.posture(), Some(DevicePosture::Folded));
    assert_eq!(geometry.device_physical_orientation, Some(DevicePhysicalOrientation::Portrait));
    assert_eq!(connection.fold_state().await.unwrap().pose(), Some(DevicePose::Closed));
    let state = connection.change_fold(fold_request(DeviceFoldTarget::Pose(DevicePose::Book), None, 0)).await.unwrap();
    assert_eq!(state.pose(), Some(DevicePose::Book));
    connection.set_device_orientation(DevicePhysicalOrientation::LandscapeLeft).await.unwrap();
    assert_eq!(device.rotation_writes().last(), Some(&rotation(90.0)));
    connection.shutdown().await;
    assert!(controller.state().await.is_err(), "The fold stops with the Session.");
}

/// A single-display device answers the fold with capability_unavailable.
#[tokio::test]
async fn single_display_session() {
    let connection = session_connection(FoldSessionADBExecutor::new(fixtures::SINGLE_DISPLAY.to_owned(), 0), None);
    let error = connection.fold_state().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(has_reason(&error, "single_built_in_display"));
    // One panel: its display carries the interface's turn, never a posture.
    let display = ScreenOutputConnection::screen_geometry(connection.as_ref()).await.unwrap().display.unwrap();
    assert!(display.panel_count == 1 && display.posture.is_none());
    connection.shutdown().await;
}

/// Setup probes the guest once: two built-in panels make a foldable, one does not.
#[tokio::test]
async fn probe() {
    let foldable = FoldSessionADBExecutor::new(fixtures::guest_output(AndroidFoldPanel::Cover, 0, (0, "CLOSED")), 0);
    let reader = AndroidADBFoldGuestReader {
        adb_path: "adb".into(),
        serial: "emulator-5560".to_owned(),
        command_executor: foldable.clone(),
        timeout_nanoseconds: 1_000_000_000,
    };
    assert_eq!(AndroidFoldLayoutProbe::probe(&reader, "emulator-5560").await, Some(fixtures::layout()));
    assert_eq!(
        foldable.commands().first().map(|command| command.arguments.clone()),
        Some(vec![
            "-s".to_owned(),
            "emulator-5560".to_owned(),
            "shell".to_owned(),
            AndroidADBFoldGuestReader::SHELL_SCRIPT.to_owned(),
        ])
    );
    let phone = AndroidADBFoldGuestReader {
        adb_path: "adb".into(),
        serial: "emulator-5554".to_owned(),
        command_executor: FoldSessionADBExecutor::new(fixtures::SINGLE_DISPLAY.to_owned(), 0),
        timeout_nanoseconds: 1_000_000_000,
    };
    assert_eq!(AndroidFoldLayoutProbe::probe(&phone, "emulator-5554").await, None);
    let failing = AndroidADBFoldGuestReader {
        adb_path: "adb".into(),
        serial: "emulator-5554".to_owned(),
        command_executor: FoldSessionADBExecutor::new(String::new(), 1),
        timeout_nanoseconds: 1_000_000_000,
    };
    assert_eq!(AndroidFoldLayoutProbe::probe(&failing, "emulator-5554").await, None);
}

struct FoldSessionADBExecutor {
    dumpsys: String,
    exit_code: i32,
    commands: Mutex<Vec<AndroidCommand>>,
}

impl FoldSessionADBExecutor {
    fn new(dumpsys: String, exit_code: i32) -> Arc<Self> {
        Arc::new(Self { dumpsys, exit_code, commands: Mutex::default() })
    }

    fn commands(&self) -> Vec<AndroidCommand> {
        self.commands.lock().unwrap().clone()
    }
}

impl CommandRunner for FoldSessionADBExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let arguments = command.arguments.join(" ");
        self.commands.lock().unwrap().push(command);
        let output = if arguments.contains("dumpsys display") {
            self.dumpsys.clone()
        } else if arguments.contains("sys.boot_completed") {
            "1\n".to_owned()
        } else {
            String::new()
        };
        if arguments.contains("pidof") {
            return Ok(CommandResult {
                termination: CommandTermination::Exited(1),
                standard_output: String::new(),
                standard_error: String::new(),
            });
        }
        Ok(CommandResult {
            termination: CommandTermination::Exited(self.exit_code),
            standard_output: output,
            standard_error: String::new(),
        })
    }
}
