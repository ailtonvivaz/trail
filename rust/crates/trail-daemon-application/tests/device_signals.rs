//! What a change made through the daemon signals to the topics that read the device again, over a
//! fake device with no tool provider: every change fails, and still signals.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{DeviceId, DeviceNamespace, EventStream};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration, ScreenReaderStateChange};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{DevicePhysicalOrientation, SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter};
use trail_tools::{AccessibilitySettingKey, RegionalChanges, ScreenReaderCommand};

struct Fixture {
    device_id: DeviceId,
    application: Arc<DaemonApplication>,
    _directory: tempfile::TempDir,
}

impl Fixture {
    fn new() -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "signals").unwrap();
        let mut device =
            DeviceDescriptorInit::new(device_id.clone(), "Signals iPhone", "iOS Test", DeviceObservedState::Started, 1);
        device.boot_identity = Some("signals-boot".to_owned());
        let adapter = Arc::new(FakeSessionAdapter::new(vec![DeviceDescriptor::new(device).unwrap()]));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-signals", vec![adapter]);
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let directory = tempfile::tempdir().unwrap();
        let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
            DaemonRuntimeService::new(configuration).unwrap(),
            directory.path().join("data"),
            directory.path().join("cache"),
        ));
        Self { device_id, application, _directory: directory }
    }

    async fn turn_the_reader_on(&self) {
        let on = ScreenReaderStateChange { enabled: Some(true), ..ScreenReaderStateChange::default() };
        self.application.screen_reader_state(&self.device_id, on, &owner()).await.unwrap_err();
    }

    async fn apply_a_language(&self) {
        let changes = RegionalChanges { languages: Some(vec!["en-US".to_owned()]), ..RegionalChanges::default() };
        self.application.apply_regional_changes(&self.device_id, &changes, &[], &owner()).await.unwrap_err();
    }
}

fn owner() -> SessionOwnerRequest {
    SessionOwnerRequest::new(SessionClientKind::Unknown, "signals-test", "tools.signals.test", "signals-test", None)
        .unwrap()
}

async fn assert_signaled(changes: &mut EventStream<()>) {
    let signal = tokio::time::timeout(Duration::from_secs(5), changes.next()).await;
    assert_eq!(signal.expect("the change signals"), Some(()));
}

async fn assert_silent(changes: &mut EventStream<()>) {
    assert!(tokio::time::timeout(Duration::from_millis(20), changes.next()).await.is_err(), "nobody changed it");
}

#[tokio::test]
async fn a_regional_change_that_fails_signals_even_on_a_device_with_no_platform_signal() {
    let fixture = Fixture::new();
    let mut changes = fixture.application.observe_regional_changes(&fixture.device_id, &owner());
    assert_silent(&mut changes).await;
    fixture.apply_a_language().await;
    assert_signaled(&mut changes).await;
}

#[tokio::test]
async fn settings_and_reader_changes_signal_on_a_device_whose_connection_has_no_settings_push() {
    let fixture = Fixture::new();
    let mut settings = fixture.application.observe_accessibility_setting_changes(&fixture.device_id).await;
    let mut reader = fixture.application.observe_screen_reader_state_changes(&fixture.device_id).await;

    fixture.turn_the_reader_on().await;
    assert_signaled(&mut reader).await;
    let key = AccessibilitySettingKey::TextSize;
    fixture.application.apply_accessibility_setting(&fixture.device_id, key, "large", &owner()).await.unwrap_err();
    assert_signaled(&mut settings).await;
}

#[tokio::test]
async fn a_switch_or_a_command_signals_that_devices_reader_and_a_plain_read_does_not() {
    let fixture = Fixture::new();
    let mut changes = fixture.application.screen_reader_changes(&fixture.device_id);
    let next = Some(ScreenReaderCommand::Next);

    let unchanged = ScreenReaderStateChange::default();
    fixture.application.screen_reader_state(&fixture.device_id, unchanged, &owner()).await.unwrap_err();
    let other = DeviceId::new(DeviceNamespace::IosSimulator, "another").unwrap();
    fixture.application.screen_reader_command(&other, next, None, &owner()).await.unwrap_err();
    assert_silent(&mut changes).await;

    fixture.turn_the_reader_on().await;
    assert_signaled(&mut changes).await;
    fixture.application.screen_reader_command(&fixture.device_id, next, None, &owner()).await.unwrap_err();
    assert_signaled(&mut changes).await;
}

#[tokio::test]
async fn a_turn_that_fails_signals_the_screen_geometry() {
    let fixture = Fixture::new();
    let mut changes = fixture.application.observe_screen_geometry_changes(&fixture.device_id, &owner());
    let turned = DevicePhysicalOrientation::LandscapeLeft;
    fixture.application.change_device_orientation(&fixture.device_id, &owner(), turned).await.unwrap_err();
    assert_signaled(&mut changes).await;
}

#[tokio::test]
async fn app_instances_refuse_system_transitions_before_any_owner_is_released() {
    let fixture = Fixture::new();
    let app = &fixture.application;
    for namespace in [DeviceNamespace::IosInstance, DeviceNamespace::AndroidInstance] {
        let id = DeviceId::new(namespace, "a".repeat(32)).unwrap();
        let expected = trail_base::TrailErrorCode::CapabilityUnavailable;
        assert_eq!(app.start_device(&id, false).await.err().unwrap().code, expected);
        assert_eq!(app.stop_device(&id).await.err().unwrap().code, expected);
        assert_eq!(app.restart_device(&id).await.err().unwrap().code, expected);
        assert_eq!(app.delete_device(&id).await.unwrap_err().code, expected);
        assert_eq!(app.take_over_device(&id).await.err().unwrap().code, expected);
        assert_eq!(app.forget_device(&id).await.unwrap_err().code, expected);
        assert_eq!(app.present_device(&id).await.err().unwrap().code, expected);
        let kind = trail_daemon_services::DaemonCaptureKind::Video;
        let error = app.start_capture(&id, kind, None, Some(true), &owner()).await.err().unwrap();
        assert_eq!(error, trail_instance::missing(&id), "a recording needs an app that is open");
    }
}
