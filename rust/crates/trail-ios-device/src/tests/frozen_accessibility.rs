//! A reading that finds the phone's accessibility daemon frozen, as behind a system dialog that is
//! still opening.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{TrailError, TrailResult};
use trail_device::ScreenContentChangeObserving as _;
use trail_ios_device_accessibility::IosDeviceAccessibilityTreeConnection as _;
use trail_ios_device_accessibility::testing::FakeRemoteAxElement;
use trail_ios_device_contracts::{IosDeviceProcess, IosDeviceSignal};
use trail_runtime::{
    DeviceSessionConnection as _, NormalizedPoint, PerceptionOutputConnection as _, PerceptionRequest,
    PlatformPerceptionObservation, SessionConnectionContext, SessionContextBindingConnection as _,
};

use super::fake_phone::{APP, FakePhone};

/// What the application shows: with nothing in it, it reads as one in the background.
const BUTTON: u64 = 2;
const DAEMON: u32 = 77;
const KILL: (u32, IosDeviceSignal) = (DAEMON, IosDeviceSignal::Kill);

/// A phone whose daemon answers nobody. Killing it brings it back when it `recovers`.
fn frozen_phone(voice_over: Option<bool>, recovers: bool) -> FakePhone {
    let phone = FakePhone::new(vec![BUTTON]);
    phone.ax.add(BUTTON, FakeRemoteAxElement::default());
    phone.ax.set_silent(true);
    let ax = phone.ax.clone();
    let mut script = phone.services.script.lock().unwrap();
    script.voice_over = voice_over;
    script.processes = vec![IosDeviceProcess { pid: DAEMON, executable: Some("/usr/libexec/axauditd".to_owned()) }];
    script.on_signal = Some(Arc::new(move || ax.set_silent(!recovers)));
    drop(script);
    phone
}

async fn read(phone: &FakePhone) -> TrailResult<PlatformPerceptionObservation> {
    phone.connection.capture_perception(&PerceptionRequest::new(APP).unwrap()).await
}

fn signals(phone: &FakePhone) -> Vec<(u32, IosDeviceSignal)> {
    phone.services.signals.lock().unwrap().clone()
}

fn reason(error: &TrailError) -> Option<&str> {
    error.detail_value("reason")
}

#[tokio::test(start_paused = true)]
async fn every_reading_someone_asks_for_restarts_a_frozen_daemon_and_reads_the_screen() {
    let phone = frozen_phone(Some(false), true);
    assert_eq!(read(&phone).await.unwrap().application_id, APP);
    assert_eq!(signals(&phone), [KILL]);

    phone.ax.set_silent(true);
    let tree = phone.connection.read_accessibility_tree(Some(APP)).await.unwrap();
    assert_eq!(tree.application_id, APP);
    assert_eq!(signals(&phone), [KILL; 2]);

    phone.ax.set_silent(true);
    phone.connection.accessibility_hit_test(NormalizedPoint::new(0.5, 0.5).unwrap()).await.unwrap();
    assert_eq!(signals(&phone), [KILL; 3]);
    phone.connection.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn readings_that_freeze_together_share_one_restart() {
    let phone = frozen_phone(Some(false), true);
    let (first, second) = tokio::join!(read(&phone), read(&phone));
    assert!(first.is_ok() && second.is_ok());
    assert_eq!(signals(&phone), [KILL]);
    phone.connection.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn a_daemon_is_left_alone_while_voice_over_is_on_or_nobody_can_tell() {
    for voice_over in [Some(true), None] {
        let phone = frozen_phone(voice_over, true);
        let error = read(&phone).await.unwrap_err();
        assert_eq!(reason(&error), Some("accessibility_service_unresponsive"), "{voice_over:?}");
        assert_eq!(signals(&phone), [], "{voice_over:?}");
        phone.connection.shutdown().await;
    }
}

#[tokio::test(start_paused = true)]
async fn a_restart_that_did_not_help_is_not_repeated_until_a_reading_works() {
    let phone = frozen_phone(Some(false), false);
    for _ in 0..2 {
        let error = read(&phone).await.unwrap_err();
        assert_eq!(reason(&error), Some("accessibility_service_unresponsive"));
        assert_eq!(signals(&phone), [KILL]);
    }
    phone.ax.set_silent(false);
    read(&phone).await.unwrap();
    phone.ax.set_silent(true);
    read(&phone).await.unwrap_err();
    assert_eq!(signals(&phone), [KILL; 2]);
    phone.connection.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn what_trail_reads_by_itself_restarts_nothing() {
    let phone = frozen_phone(Some(false), true);
    phone.connection.bind_session(SessionConnectionContext::new(
        Arc::new(|| Box::pin(async { Some(APP.to_owned()) })),
        Arc::new(|request| Box::pin(async move { Err(request.required_error()) })),
    ));
    let changes = phone.connection.screen_content_changes().await.unwrap();
    // Time is virtual: enough for several polls to give up on the daemon.
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert!(phone.ax.transports().len() > 2, "the poll did not read");
    assert_eq!(signals(&phone), []);
    drop(changes);
    phone.connection.shutdown().await;
}
