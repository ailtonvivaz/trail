//! What Trail turned on is put back when the daemon stops, or on the next acquisition when the
//! daemon died.

use std::sync::Mutex;

use async_trait::async_trait;
use trail_android::{
    AndroidScreenReaderConnection, AndroidSpeechRateSetting, AndroidTalkBackCursorMove, AndroidTalkBackObservation,
    AndroidTalkBackRestoreFiles, AndroidTalkBackRestoreMoment, AndroidTalkBackRestoreRecord, AndroidTalkBackSettings,
    AndroidTalkBackShortcut, AndroidTalkBackSpeechVolume, AndroidTalkBackVariant, process_owner, restore_talkback,
};
use trail_base::{Capabilities, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{DeviceSessionConnection, NormalizedPoint, SessionTeardownReport};

fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, "Restore_AVD").unwrap()
}

fn original() -> AndroidTalkBackSettings {
    AndroidTalkBackSettings::new(
        Some("com.example/.Service".to_owned()),
        Some("1".to_owned()),
        Some("com.google.android.tts".to_owned()),
    )
}

fn files() -> (tempfile::TempDir, AndroidTalkBackRestoreFiles) {
    let directory = tempfile::tempdir().unwrap();
    let files = AndroidTalkBackRestoreFiles::new(directory.path());
    (directory, files)
}

fn dead_daemons_record() -> AndroidTalkBackRestoreRecord {
    AndroidTalkBackRestoreRecord { settings: original(), owner: "dead-daemon".to_owned() }
}

#[derive(Default)]
struct FakeTalkBackConnection {
    applied: Mutex<Vec<AndroidTalkBackSettings>>,
    fail_apply: bool,
}

impl Capabilities for FakeTalkBackConnection {}

#[async_trait]
impl DeviceSessionConnection for FakeTalkBackConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl AndroidScreenReaderConnection for FakeTalkBackConnection {
    async fn talkback_observation_now(&self) -> TrailResult<AndroidTalkBackObservation> {
        Ok(AndroidTalkBackObservation::new(vec![AndroidTalkBackVariant::GOOGLE], None, false))
    }

    async fn talkback_settings(&self) -> TrailResult<AndroidTalkBackSettings> {
        Ok(AndroidTalkBackSettings::default())
    }

    async fn prepare_talkback(&self, _variant: AndroidTalkBackVariant) -> TrailResult<()> {
        Ok(())
    }

    async fn apply_talkback_settings(&self, settings: &AndroidTalkBackSettings) -> TrailResult<()> {
        if self.fail_apply {
            return Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "adb did not answer"));
        }
        self.applied.lock().unwrap().push(settings.clone());
        Ok(())
    }

    async fn talkback_version_name(&self, _variant: AndroidTalkBackVariant) -> TrailResult<Option<String>> {
        Ok(None)
    }

    async fn send_talkback_shortcut(&self, _shortcut: AndroidTalkBackShortcut) -> TrailResult<()> {
        Ok(())
    }

    async fn speech_rate_setting(&self) -> TrailResult<i64> {
        Ok(AndroidSpeechRateSetting::NORMAL)
    }

    async fn set_speech_rate_setting(&self, _rate: i64) -> TrailResult<()> {
        Ok(())
    }

    async fn talkback_move_cursor(&self, _point: NormalizedPoint) -> TrailResult<AndroidTalkBackCursorMove> {
        Ok(AndroidTalkBackCursorMove::Finger)
    }

    async fn talkback_two_finger_swipe(&self, _from: NormalizedPoint, _to: NormalizedPoint) -> TrailResult<()> {
        Ok(())
    }

    async fn send_system_back(&self) -> TrailResult<()> {
        Ok(())
    }
}

#[tokio::test]
async fn each_moment_restores_only_its_own_records_and_drops_them() {
    use AndroidTalkBackRestoreMoment::{Acquisition, RuntimeShutdown};
    for (moment, own_record, restores) in [
        (Acquisition, false, true),
        (Acquisition, true, false),
        (RuntimeShutdown, true, true),
        (RuntimeShutdown, false, false),
    ] {
        let (_directory, files) = files();
        let owner = if own_record { process_owner().to_owned() } else { "dead-daemon".to_owned() };
        files.save(&AndroidTalkBackRestoreRecord { settings: original(), owner }, &device_id()).unwrap();
        let connection = FakeTalkBackConnection::default();

        let restored = restore_talkback(&connection, moment, &device_id(), &files).await;

        assert_eq!(restored, restores, "{moment:?} {own_record}");
        let applied = if restores { vec![original()] } else { Vec::new() };
        assert_eq!(*connection.applied.lock().unwrap(), applied);
        assert_eq!(files.load(&device_id()).unwrap().is_none(), restores);
    }
}

#[tokio::test]
async fn a_failed_write_keeps_the_record_for_the_next_chance() {
    let (_directory, files) = files();
    files.save(&dead_daemons_record(), &device_id()).unwrap();
    let connection = FakeTalkBackConnection { fail_apply: true, ..Default::default() };

    let restored = restore_talkback(&connection, AndroidTalkBackRestoreMoment::Acquisition, &device_id(), &files).await;

    assert!(!restored);
    assert_eq!(files.load(&device_id()).unwrap().map(|record| record.settings), Some(original()));
}

#[tokio::test]
async fn no_record_restores_nothing() {
    let (_directory, files) = files();
    let connection = FakeTalkBackConnection::default();

    let moment = AndroidTalkBackRestoreMoment::RuntimeShutdown;
    assert!(!restore_talkback(&connection, moment, &device_id(), &files).await);
    assert!(connection.applied.lock().unwrap().is_empty());
}

#[test]
fn a_record_round_trips_with_its_owner_and_absent_settings() {
    let (_directory, files) = files();
    let settings = AndroidTalkBackSettings {
        speech_volume: Some(AndroidTalkBackSpeechVolume::original(None)),
        ..AndroidTalkBackSettings::new(None, Some("0".to_owned()), None)
    };
    files.save(&AndroidTalkBackRestoreRecord::new(settings.clone()), &device_id()).unwrap();

    let record = files.load(&device_id()).unwrap().unwrap();

    assert_eq!(record.settings, settings);
    assert_eq!(record.owner, process_owner());
}
