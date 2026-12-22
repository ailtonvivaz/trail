//! What Trail changed on a device is written before the change and undone later.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use time::OffsetDateTime;
use trail_base::{Capabilities, ContinuousRuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::DeviceSessionConnection;

use crate::testing::*;
use crate::{
    DeviceId, DeviceRestoreCoordinator, DeviceRestoreEntry, DeviceRestoreKey, DeviceRestoreLedger,
    DeviceRestoreLifetime, DeviceRestoreMoment, DeviceRestoreProcess, DeviceRestoring,
    FileDeviceRestoreLedger, InMemoryDeviceRestoreLedger,
};

fn entry(key: DeviceRestoreKey, original: &str, owner: &str, session: &str) -> DeviceRestoreEntry {
    DeviceRestoreEntry {
        key,
        original: original.as_bytes().to_vec(),
        lifetime: DeviceRestoreLifetime::Session,
        owner: owner.to_owned(),
        session_id: session.to_owned(),
        recorded_at: OffsetDateTime::from_unix_timestamp(100).unwrap(),
    }
}

fn own_entry(key: DeviceRestoreKey, original: &str) -> DeviceRestoreEntry {
    entry(key, original, DeviceRestoreProcess::owner(), "session")
}

fn restore_device(native: &str) -> DeviceId {
    id(AndroidEmulator, native)
}

#[test]
fn each_moment_picks_its_own_entries() {
    let make = |owner: &str, lifetime, session: &str| {
        let mut made = entry(DeviceRestoreKey::CLIPBOARD_TEXT, "x", owner, session);
        made.lifetime = lifetime;
        made
    };
    let own_session = make("me", DeviceRestoreLifetime::Session, "s1");
    let own_earlier = make("me", DeviceRestoreLifetime::Session, "s0");
    let own_daemon = make("me", DeviceRestoreLifetime::Daemon, "s0");
    let dead_daemon = make("dead", DeviceRestoreLifetime::Daemon, "s9");

    let picks = |moment: &DeviceRestoreMoment| {
        [&own_session, &own_earlier, &own_daemon, &dead_daemon].map(|e| moment.applies_to(e, "me"))
    };
    assert_eq!(
        picks(&DeviceRestoreMoment::Acquisition {
            session_id: "s1".into()
        }),
        [false, true, false, true]
    );
    assert_eq!(
        picks(&DeviceRestoreMoment::SessionEnd {
            session_id: "s1".into()
        }),
        [true, false, false, false]
    );
    assert_eq!(
        picks(&DeviceRestoreMoment::RuntimeShutdown),
        [true, true, true, false]
    );
}

#[test]
fn the_ledger_keeps_the_first_original_of_a_key() {
    let directory = tempfile::tempdir().unwrap();
    let file = FileDeviceRestoreLedger::new(directory.path().join("ledger"));
    let memory = InMemoryDeviceRestoreLedger::new();
    let device = restore_device("ledger-first");
    for ledger in [&memory as &dyn DeviceRestoreLedger, &file] {
        ledger
            .record(
                own_entry(DeviceRestoreKey::LOCATION_SIMULATION, "first"),
                &device,
            )
            .unwrap();
        ledger
            .record(
                own_entry(DeviceRestoreKey::LOCATION_SIMULATION, "second"),
                &device,
            )
            .unwrap();
        ledger
            .record(own_entry(DeviceRestoreKey::CLIPBOARD_TEXT, "clip"), &device)
            .unwrap();
        let entries = ledger.entries(&device).unwrap();
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].original, b"first");
        ledger
            .remove(&DeviceRestoreKey::LOCATION_SIMULATION, &device)
            .unwrap();
        let keys: Vec<_> = ledger
            .entries(&device)
            .unwrap()
            .into_iter()
            .map(|e| e.key)
            .collect();
        assert_eq!(keys, [DeviceRestoreKey::CLIPBOARD_TEXT]);
    }
}

fn files(directory: &std::path::Path) -> Vec<String> {
    let mut names: Vec<_> = std::fs::read_dir(directory)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

#[test]
fn the_file_ledger_survives_a_restart_and_is_named_by_a_hash() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("ledger");
    let ledger = FileDeviceRestoreLedger::new(&directory);
    let device = restore_device("Pixel_Physical");
    ledger
        .record(
            own_entry(DeviceRestoreKey::CLIPBOARD_TEXT, "before"),
            &device,
        )
        .unwrap();

    let reopened = FileDeviceRestoreLedger::new(&directory);
    let originals: Vec<_> = reopened
        .entries(&device)
        .unwrap()
        .into_iter()
        .map(|e| e.original)
        .collect();
    assert_eq!(originals, [b"before".to_vec()]);
    assert!(
        reopened
            .entries(&restore_device("Other"))
            .unwrap()
            .is_empty()
    );

    let names = files(&directory);
    assert_eq!(names.len(), 1);
    assert!(!names[0].contains("Pixel"));
    let json = std::fs::read_to_string(directory.join(&names[0])).unwrap();
    assert!(json.contains(r#""original":"YmVmb3Jl""#), "{json}");
    assert!(json.contains(r#""recordedAt":100000"#), "{json}");

    reopened
        .remove(&DeviceRestoreKey::CLIPBOARD_TEXT, &device)
        .unwrap();
    assert!(reopened.entries(&device).unwrap().is_empty());
    assert!(files(&directory).is_empty());
    reopened
        .remove(&DeviceRestoreKey::CLIPBOARD_TEXT, &device)
        .unwrap();
}

#[test]
fn a_corrupt_ledger_file_is_set_aside_and_the_ledger_starts_empty() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("ledger");
    let ledger = FileDeviceRestoreLedger::new(&directory);
    let device = restore_device("corrupt");
    ledger
        .record(own_entry(DeviceRestoreKey::CLIPBOARD_TEXT, "a"), &device)
        .unwrap();
    std::fs::write(directory.join(&files(&directory)[0]), "not json").unwrap();
    assert!(ledger.entries(&device).unwrap().is_empty());
    let quarantined = files(&directory)
        .into_iter()
        .find(|name| name.contains(".corrupt-"))
        .unwrap();
    assert_eq!(
        std::fs::read(directory.join(quarantined)).unwrap(),
        b"not json"
    );
    ledger
        .record(own_entry(DeviceRestoreKey::CLIPBOARD_TEXT, "b"), &device)
        .unwrap();
    assert_eq!(ledger.entries(&device).unwrap()[0].original, b"b");
}

#[test]
fn a_read_error_other_than_a_missing_file_never_overwrites_pending_entries() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("ledger");
    let ledger = FileDeviceRestoreLedger::new(&directory);
    let device = restore_device("unreadable");
    ledger
        .record(own_entry(DeviceRestoreKey::CLIPBOARD_TEXT, "a"), &device)
        .unwrap();
    // A directory where the file was cannot be read as a file, on every host.
    let file = directory.join(&files(&directory)[0]);
    std::fs::remove_file(&file).unwrap();
    std::fs::create_dir(&file).unwrap();

    assert!(ledger.entries(&device).is_err());
    assert!(
        ledger
            .record(
                own_entry(DeviceRestoreKey::LOCATION_SIMULATION, "b"),
                &device
            )
            .is_err()
    );
    assert!(
        ledger
            .remove(&DeviceRestoreKey::CLIPBOARD_TEXT, &device)
            .is_err()
    );
    assert!(file.is_dir());
}

/// Restores what it is asked, after failing the first `failures` attempts.
#[derive(Default)]
struct Connection {
    failures: AtomicUsize,
    restored: Mutex<Vec<DeviceRestoreKey>>,
}

impl Capabilities for Connection {}

#[async_trait]
impl DeviceSessionConnection for Connection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> trail_runtime::SessionTeardownReport {
        trail_runtime::SessionTeardownReport::clean()
    }
}

#[async_trait]
impl DeviceRestoring for Connection {
    async fn restore(&self, entry: &DeviceRestoreEntry) -> TrailResult<()> {
        if self
            .failures
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |left| {
                left.checked_sub(1)
            })
            .is_ok()
        {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The device did not answer.",
            ));
        }
        crate::locked(&self.restored).push(entry.key.clone());
        Ok(())
    }
}

fn coordinator(ledger: Arc<dyn DeviceRestoreLedger>) -> DeviceRestoreCoordinator {
    DeviceRestoreCoordinator::new(
        restore_device("restore"),
        ledger,
        Arc::new(ContinuousRuntimeClock),
        5_000_000_000,
    )
}

fn session_end() -> DeviceRestoreMoment {
    DeviceRestoreMoment::SessionEnd {
        session_id: "s1".into(),
    }
}

#[tokio::test]
async fn a_change_is_undone_at_its_moment() {
    let ledger = Arc::new(InMemoryDeviceRestoreLedger::new());
    let coordinator = coordinator(ledger.clone());
    let connection = Arc::new(Connection::default());
    coordinator
        .record(
            DeviceRestoreKey::LOCATION_SIMULATION,
            b"x".to_vec(),
            DeviceRestoreLifetime::Session,
            "s1",
        )
        .unwrap();
    coordinator
        .record(
            DeviceRestoreKey::SCREEN_READER_TALK_BACK,
            b"y".to_vec(),
            DeviceRestoreLifetime::Daemon,
            "s1",
        )
        .unwrap();

    let report = coordinator.apply(session_end(), connection.clone()).await;
    assert_eq!(report.restored, [DeviceRestoreKey::LOCATION_SIMULATION]);
    assert_eq!(ledger.entries(&coordinator.device_id).unwrap().len(), 1);

    coordinator
        .apply(DeviceRestoreMoment::RuntimeShutdown, connection.clone())
        .await;
    assert_eq!(
        *crate::locked(&connection.restored),
        [
            DeviceRestoreKey::LOCATION_SIMULATION,
            DeviceRestoreKey::SCREEN_READER_TALK_BACK
        ]
    );
    assert!(ledger.entries(&coordinator.device_id).unwrap().is_empty());
}

#[tokio::test]
async fn what_a_dead_daemon_left_is_undone_at_acquisition() {
    let ledger = Arc::new(InMemoryDeviceRestoreLedger::new());
    let coordinator = coordinator(ledger.clone());
    let left = entry(
        DeviceRestoreKey::ACCESSIBILITY_REDUCE_MOTION,
        "false",
        "a-daemon-that-died",
        "old",
    );
    ledger.record(left, &coordinator.device_id).unwrap();
    let connection = Arc::new(Connection::default());
    let report = coordinator
        .apply(
            DeviceRestoreMoment::Acquisition {
                session_id: "new".into(),
            },
            connection,
        )
        .await;
    assert_eq!(
        report.restored,
        [DeviceRestoreKey::ACCESSIBILITY_REDUCE_MOTION]
    );
    assert!(ledger.entries(&coordinator.device_id).unwrap().is_empty());
}

#[tokio::test]
async fn a_failed_undo_stays_is_reported_without_the_value_and_is_retried() {
    let ledger = Arc::new(InMemoryDeviceRestoreLedger::new());
    let coordinator = coordinator(ledger.clone());
    let connection = Arc::new(Connection {
        failures: AtomicUsize::new(2),
        ..Default::default()
    });
    for key in [
        DeviceRestoreKey::CLIPBOARD_TEXT,
        DeviceRestoreKey::LOCATION_SIMULATION,
    ] {
        coordinator
            .record(
                key,
                b"secret".to_vec(),
                DeviceRestoreLifetime::Session,
                "s1",
            )
            .unwrap();
    }

    coordinator.apply(session_end(), connection.clone()).await;
    let pending = coordinator.pending_diagnostics();
    let codes: Vec<_> = pending.iter().map(|d| d.code.as_str()).collect();
    assert_eq!(
        codes,
        ["restore_pending", "ios_device_location_simulation_active"]
    );
    assert!(
        pending[0]
            .fields
            .iter()
            .any(|f| f.key == "restoreKey" && f.value == "clipboard.text")
    );
    assert!(pending.iter().all(|d| !d.message.contains("secret")));
    assert!(
        pending
            .iter()
            .flat_map(|d| &d.fields)
            .all(|f| !f.value.contains("secret"))
    );
    assert_eq!(ledger.entries(&coordinator.device_id).unwrap().len(), 2);

    coordinator.apply(session_end(), connection).await;
    assert!(coordinator.pending_diagnostics().is_empty());
    assert!(ledger.entries(&coordinator.device_id).unwrap().is_empty());
}

struct ThrowingLedger;

impl DeviceRestoreLedger for ThrowingLedger {
    fn record(&self, _: DeviceRestoreEntry, _: &DeviceId) -> TrailResult<()> {
        Err(TrailError::new(TrailErrorCode::Internal, "Disk full."))
    }

    fn entries(&self, _: &DeviceId) -> TrailResult<Vec<DeviceRestoreEntry>> {
        Ok(Vec::new())
    }

    fn remove(&self, _: &DeviceRestoreKey, _: &DeviceId) -> TrailResult<()> {
        Ok(())
    }
}

#[test]
fn a_ledger_that_cannot_be_written_fails_the_record() {
    let result = coordinator(Arc::new(ThrowingLedger)).record(
        DeviceRestoreKey::CLIPBOARD_TEXT,
        b"x".to_vec(),
        DeviceRestoreLifetime::Session,
        "s1",
    );
    assert_eq!(result.unwrap_err().code, TrailErrorCode::Internal);
}

#[test]
fn a_forgotten_entry_is_gone() {
    let ledger = Arc::new(InMemoryDeviceRestoreLedger::new());
    let coordinator = coordinator(ledger.clone());
    coordinator
        .record(
            DeviceRestoreKey::LOCATION_SIMULATION,
            b"x".to_vec(),
            DeviceRestoreLifetime::Session,
            "s1",
        )
        .unwrap();
    coordinator
        .forget(&DeviceRestoreKey::LOCATION_SIMULATION)
        .unwrap();
    assert!(ledger.entries(&coordinator.device_id).unwrap().is_empty());
}
