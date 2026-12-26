use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use tempfile::TempDir;
use trail_daemon_services::{CaptureSettings, DaemonCaptureSettingsStore};
use trail_device::{SystemAudioPermission, SystemAudioRecordingIntent};

fn intent(outcome: SystemAudioPermission) -> Arc<SystemAudioRecordingIntent> {
    Arc::new(SystemAudioRecordingIntent::new(Arc::new(move || outcome)))
}

fn counting_intent() -> (Arc<SystemAudioRecordingIntent>, Arc<AtomicUsize>) {
    let count = Arc::new(AtomicUsize::new(0));
    let counted = count.clone();
    let intent = Arc::new(SystemAudioRecordingIntent::new(Arc::new(move || {
        counted.fetch_add(1, Ordering::SeqCst);
        SystemAudioPermission::Granted
    })));
    (intent, count)
}

fn make_store(directory: &TempDir) -> DaemonCaptureSettingsStore {
    DaemonCaptureSettingsStore::new(directory.path(), intent(SystemAudioPermission::Granted))
}

fn settings(records_device_sound: bool, sound_reminder_suppressed: bool) -> CaptureSettings {
    CaptureSettings { records_device_sound, sound_reminder_suppressed }
}

#[test]
fn a_trail_never_told_anything_records_no_sound_and_asks_about_nothing() {
    let directory = TempDir::new().unwrap();

    let state = make_store(&directory).state();

    assert_eq!(state.settings, settings(false, false));
    assert_eq!(state.system_audio_permission, SystemAudioPermission::NotDetermined);
}

#[tokio::test]
async fn a_change_touches_only_its_fields_and_is_on_disk_before_the_answer_comes_back() {
    let directory = TempDir::new().unwrap();
    let store = make_store(&directory);

    let after_reminder = store.change(None, Some(true)).await.unwrap();
    assert_eq!(after_reminder.settings, settings(false, true));
    let after_sound = store.change(Some(true), None).await.unwrap();
    assert_eq!(after_sound.settings, settings(true, true));

    assert_eq!(make_store(&directory).settings(), after_sound.settings);
}

#[tokio::test]
async fn an_empty_change_is_refused() {
    let directory = TempDir::new().unwrap();

    assert!(make_store(&directory).change(None, None).await.is_err());
}

#[tokio::test]
async fn a_change_wakes_the_observers_and_one_that_changes_nothing_does_not() {
    let directory = TempDir::new().unwrap();
    let store = make_store(&directory);
    let mut changes = store.changes();

    store.change(Some(false), None).await.unwrap(); // already false
    store.change(None, Some(true)).await.unwrap();

    assert!(changes.next().await.is_some());
}

#[test]
fn a_file_trail_cannot_read_falls_back_to_the_defaults() {
    let directory = TempDir::new().unwrap();
    std::fs::write(directory.path().join("capture-settings.json"), b"not json").unwrap();

    assert_eq!(make_store(&directory).settings(), CaptureSettings::default());
}

#[tokio::test]
async fn turning_the_sound_on_is_the_gesture_it_probes_once_and_reports_the_outcome() {
    let directory = TempDir::new().unwrap();
    let (intent, probes) = counting_intent();
    let store = DaemonCaptureSettingsStore::new(directory.path(), intent.clone());

    assert!(!intent.is_allowed());
    let on = store.change(Some(true), None).await.unwrap();
    assert_eq!(on.system_audio_permission, SystemAudioPermission::Granted);
    assert!(intent.is_allowed());
    assert_eq!(probes.load(Ordering::SeqCst), 1);

    // Other changes and a repeated "on" never probe again.
    store.change(Some(true), Some(true)).await.unwrap();
    assert_eq!(probes.load(Ordering::SeqCst), 1);

    store.change(Some(false), None).await.unwrap();
    assert!(!intent.is_allowed());
}

#[tokio::test]
async fn a_refused_permission_keeps_the_setting_on_and_says_denied() {
    let directory = TempDir::new().unwrap();
    let store = DaemonCaptureSettingsStore::new(directory.path(), intent(SystemAudioPermission::Denied));

    let state = store.change(Some(true), None).await.unwrap();

    assert!(state.settings.records_device_sound);
    assert_eq!(state.system_audio_permission, SystemAudioPermission::Denied);
}

#[test]
fn starting_with_the_setting_on_re_opens_the_gate_without_probing() {
    let directory = TempDir::new().unwrap();
    let file = directory.path().join("capture-settings.json");
    std::fs::write(file, serde_json::to_vec(&settings(true, false)).unwrap()).unwrap();
    let (intent, probes) = counting_intent();
    let store = DaemonCaptureSettingsStore::new(directory.path(), intent.clone());

    assert!(store.settings().records_device_sound);
    assert!(intent.is_allowed());
    assert_eq!(probes.load(Ordering::SeqCst), 0);
    assert_eq!(store.state().system_audio_permission, SystemAudioPermission::NotDetermined);
}

#[tokio::test]
async fn the_sound_of_a_recording_is_the_override_else_the_setting() {
    let directory = TempDir::new().unwrap();
    let store = make_store(&directory);

    assert!(!store.effective_sound(None));
    assert!(store.effective_sound(Some(true)));
    store.change(Some(true), None).await.unwrap();
    assert!(store.effective_sound(None));
    assert!(!store.effective_sound(Some(false)));
}

#[tokio::test]
async fn a_permission_outcome_reported_by_a_recording_wakes_the_observers() {
    let directory = TempDir::new().unwrap();
    let intent = intent(SystemAudioPermission::Granted);
    let store = DaemonCaptureSettingsStore::new(directory.path(), intent.clone());
    let mut changes = store.changes();

    intent.report(SystemAudioPermission::Denied);

    assert!(changes.next().await.is_some());
    assert_eq!(store.state().system_audio_permission, SystemAudioPermission::Denied);
}

#[tokio::test]
async fn tap_creating_code_is_refused_until_the_gesture() {
    let intent = intent(SystemAudioPermission::Granted);

    assert!(intent.assert_allowed().is_err());
    intent.grant().await;
    intent.assert_allowed().unwrap();
}
