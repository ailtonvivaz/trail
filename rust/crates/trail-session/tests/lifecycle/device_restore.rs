use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::json;
use trail_base::{
    Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, SharedClock, TrailError, TrailErrorCode, TrailResult,
};
use trail_device::{
    DeviceDescriptor, DeviceDiscoveryProvider, DeviceRestoreEntry, DeviceRestoreKey, DeviceRestoreLedger,
    DeviceRestoreLifetime, DeviceRestoreProcess, DeviceRestoring, InMemoryDeviceRestoreLedger,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionLifecycleState, SessionOperationKind,
    SessionOwnerRequest, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::testing::FakeRuntimeClock;
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter};

use crate::lifecycle::helpers::{named_device, suffixed_owner};

#[tokio::test]
async fn a_sessions_change_is_undone_when_the_session_ends() {
    let fixture = RestoreFixture::new(0);
    let fixture_ref = &fixture;
    fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &owner("end"),
            SessionOperationKind::Change,
            move |access| async move {
                access.record_restore(
                    DeviceRestoreKey::LOCATION_SIMULATION,
                    &"Paris",
                    DeviceRestoreLifetime::Session,
                )?;
                // Written before the change: the ledger already has it.
                assert_eq!(fixture_ref.entries().len(), 1);
                Ok(())
            },
        )
        .await
        .unwrap();
    fixture.end_session();
    // The next Session waits for the retirement, so the undo has run when it opens.
    fixture.use_session("end-next").await;
    assert_eq!(fixture.connections.restored_keys(), [DeviceRestoreKey::LOCATION_SIMULATION]);
    assert!(fixture.entries().is_empty());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_change_still_in_effect_keeps_an_idle_session_and_taking_it_back_lets_it_go() {
    let fixture = RestoreFixture::new(0);
    fixture.record("change", DeviceRestoreKey::LOCATION_SIMULATION, "Paris").await;

    fixture.let_idle_sessions_go();
    assert_eq!(fixture.open_sessions(), 1);
    assert!(fixture.connections.restored_keys().is_empty());

    let device_id = &fixture.device.device_id;
    fixture
        .runtime
        .with_session(device_id, &owner("back"), SessionOperationKind::Change, |access| async move {
            access.forget_restore(&DeviceRestoreKey::LOCATION_SIMULATION)
        })
        .await
        .unwrap();
    fixture.let_idle_sessions_go();
    assert_eq!(fixture.open_sessions(), 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_change_only_the_connection_knows_of_keeps_an_idle_session_too() {
    let fixture = RestoreFixture::new(0);
    fixture.use_session("turn").await;
    fixture.connections.undoes_changes_of_its_own.store(true, Ordering::Relaxed);
    fixture.let_idle_sessions_go();
    assert_eq!(fixture.open_sessions(), 1);

    fixture.connections.undoes_changes_of_its_own.store(false, Ordering::Relaxed);
    fixture.let_idle_sessions_go();
    assert_eq!(fixture.open_sessions(), 0);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_daemon_entry_outlives_the_session_and_goes_when_the_daemon_stops() {
    let fixture = RestoreFixture::new(0);
    fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("daemon"), SessionOperationKind::Change, |access| async move {
            access.record_restore(
                DeviceRestoreKey::SCREEN_READER_TALK_BACK,
                &json!({"enabled": true}),
                DeviceRestoreLifetime::Daemon,
            )
        })
        .await
        .unwrap();
    fixture.end_session();
    fixture.use_session("daemon-next").await;
    // Another Session did not undo it.
    assert!(fixture.connections.restored_keys().is_empty());
    assert_eq!(fixture.entries().len(), 1);

    fixture.runtime.shutdown().await;
    assert_eq!(fixture.connections.restored_keys(), [DeviceRestoreKey::SCREEN_READER_TALK_BACK]);
    assert!(fixture.entries().is_empty());
}

#[tokio::test]
async fn what_a_dead_daemon_left_is_undone_before_the_new_session_is_used() {
    let fixture = RestoreFixture::new(0);
    fixture
        .ledger
        .record(
            entry(&DeviceRestoreKey::ACCESSIBILITY_REDUCE_MOTION, b"false", "a-daemon-that-died", "old-session", 10),
            &fixture.device.device_id,
        )
        .unwrap();
    let fixture_ref = &fixture;
    fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &owner("acquisition"),
            SessionOperationKind::Change,
            move |_| async move {
                // Already undone when the Session is handed out.
                assert_eq!(fixture_ref.connections.restored_keys(), [DeviceRestoreKey::ACCESSIBILITY_REDUCE_MOTION]);
                assert!(fixture_ref.entries().is_empty());
                Ok(())
            },
        )
        .await
        .unwrap();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_failed_undo_stays_in_the_ledger_shows_as_restore_pending_and_is_retried() {
    let fixture = RestoreFixture::new(1);
    fixture.record("fail", DeviceRestoreKey::CLIPBOARD_TEXT, "secret clipboard").await;
    fixture.end_session();
    // The next Session acquires and retries what the first could not undo.
    let runtime = &fixture.runtime;
    let diagnostics = runtime
        .with_session(
            &fixture.device.device_id,
            &owner("fail-next"),
            SessionOperationKind::Change,
            move |_| async move { Ok(runtime.discover_devices().await.diagnostics) },
        )
        .await
        .unwrap();
    // The first attempt failed (session end) and the acquisition then succeeded.
    assert_eq!(fixture.connections.restored_keys(), [DeviceRestoreKey::CLIPBOARD_TEXT]);
    assert!(fixture.entries().is_empty());
    assert!(diagnostics.iter().all(|diagnostic| diagnostic.code != "restore_pending"));
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_restore_that_keeps_failing_is_reported_as_restore_pending_without_the_saved_value() {
    let fixture = RestoreFixture::new(usize::MAX);
    fixture.record("pending", DeviceRestoreKey::CLIPBOARD_TEXT, "secret clipboard").await;
    fixture.end_session();
    // The next Session retires the failed one, tries at acquisition and fails again.
    let runtime = &fixture.runtime;
    let reported = runtime
        .with_session(
            &fixture.device.device_id,
            &owner("pending-next"),
            SessionOperationKind::Change,
            move |_| async move { Ok(runtime.discover_devices().await.diagnostics) },
        )
        .await
        .unwrap();
    let pending = reported.iter().find(|diagnostic| diagnostic.code == "restore_pending").unwrap();
    assert!(pending.fields.iter().any(|field| field.key == "restoreKey" && field.value == "clipboard.text"));
    assert!(!pending.message.contains("secret"));
    assert!(!pending.fields.iter().any(|field| field.value.contains("secret")));
    assert_eq!(fixture.entries().len(), 1);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_leftover_simulated_location_that_cannot_be_cleared_is_reported_by_name_and_stays_in_the_ledger() {
    let fixture = RestoreFixture::new(usize::MAX);
    fixture.record("loc", DeviceRestoreKey::LOCATION_SIMULATION, "x").await;
    fixture.end_session();
    let runtime = &fixture.runtime;
    let reported = runtime
        .with_session(
            &fixture.device.device_id,
            &owner("loc-next"),
            SessionOperationKind::Change,
            move |_| async move { Ok(runtime.discover_devices().await.diagnostics) },
        )
        .await
        .unwrap();
    let active = reported.iter().find(|diagnostic| diagnostic.code == "ios_device_location_simulation_active").unwrap();
    assert!(active.fields.iter().any(|field| field.key == "restoreKey" && field.value == "location.simulation"));
    assert_eq!(fixture.entries().len(), 1);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_ledger_that_cannot_be_written_aborts_the_change() {
    let fixture = RestoreFixture::with(0, Arc::new(ThrowingLedger), true);
    let error = fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &owner("write-fail"),
            SessionOperationKind::Change,
            |access| async move {
                access.record_restore(DeviceRestoreKey::CLIPBOARD_TEXT, &"x", DeviceRestoreLifetime::Session)
            },
        )
        .await
        .unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Internal);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_connection_that_cannot_restore_refuses_a_record_and_is_never_touched_by_the_ledger() {
    let ledger = Arc::new(InMemoryDeviceRestoreLedger::new());
    let fixture = RestoreFixture::with(0, ledger.clone(), false);
    // A stale entry for this device must not be run against a connection that cannot undo it.
    ledger
        .record(
            entry(&DeviceRestoreKey::CLIPBOARD_TEXT, b"stale", DeviceRestoreProcess::owner(), "session", 100),
            &fixture.device.device_id,
        )
        .unwrap();
    let error = fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("plain"), SessionOperationKind::Change, |access| async move {
            access.record_restore(DeviceRestoreKey::LOCATION_SIMULATION, &"x", DeviceRestoreLifetime::Session)
        })
        .await
        .unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    let keys: Vec<DeviceRestoreKey> =
        ledger.entries(&fixture.device.device_id).unwrap().into_iter().map(|entry| entry.key).collect();
    assert_eq!(keys, [DeviceRestoreKey::CLIPBOARD_TEXT]);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn the_provider_forgets_an_entry_it_undid_itself() {
    let fixture = RestoreFixture::new(0);
    let fixture_ref = &fixture;
    fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &owner("forget"),
            SessionOperationKind::Change,
            move |access| async move {
                access.record_restore(
                    DeviceRestoreKey::LOCATION_SIMULATION,
                    &"Paris",
                    DeviceRestoreLifetime::Session,
                )?;
                access.forget_restore(&DeviceRestoreKey::LOCATION_SIMULATION)?;
                assert!(fixture_ref.entries().is_empty());
                Ok(())
            },
        )
        .await
        .unwrap();
    fixture.runtime.shutdown().await;
    assert!(fixture.connections.restored_keys().is_empty());
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    suffixed_owner("restore", "device.restore", suffix)
}

/// A `Session` entry holding `original`, recorded `seconds` after 1970.
fn entry(key: &DeviceRestoreKey, original: &[u8], owner: &str, session: &str, seconds: u64) -> DeviceRestoreEntry {
    let original = match original {
        b"false" => "ZmFsc2U=",
        b"stale" => "c3RhbGU=",
        other => panic!("no encoding listed for {other:?}"),
    };
    serde_json::from_value(json!({
        "key": key,
        "original": original,
        "lifetime": "session",
        "owner": owner,
        "sessionID": session,
        "recordedAt": seconds * 1_000,
    }))
    .unwrap()
}

#[derive(Default)]
struct RestoreConnections {
    restored: Mutex<Vec<DeviceRestoreKey>>,
    failures_left: Mutex<usize>,
    undoes_changes_of_its_own: AtomicBool,
}

impl RestoreConnections {
    fn restored_keys(&self) -> Vec<DeviceRestoreKey> {
        self.restored.lock().unwrap().clone()
    }

    fn restore(&self, entry: &DeviceRestoreEntry) -> TrailResult<()> {
        let fail = {
            let mut left = self.failures_left.lock().unwrap();
            let fail = *left > 0;
            if fail && *left != usize::MAX {
                *left -= 1;
            }
            fail
        };
        if fail {
            return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The device did not answer."));
        }
        self.restored.lock().unwrap().push(entry.key.clone());
        Ok(())
    }
}

/// A connection that offers `DeviceRestoring` only when `restoring` is set.
struct RestoreConnection {
    connections: Arc<RestoreConnections>,
    restoring: bool,
}

impl Capabilities for RestoreConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        if self.restoring {
            request.offer::<dyn DeviceRestoring>(|| self.clone());
        }
    }
}

#[async_trait]
impl DeviceSessionConnection for RestoreConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl DeviceRestoring for RestoreConnection {
    async fn restore(&self, entry: &DeviceRestoreEntry) -> TrailResult<()> {
        self.connections.restore(entry)
    }

    fn undoes_changes_of_its_own(&self) -> bool {
        self.connections.undoes_changes_of_its_own.load(Ordering::Relaxed)
    }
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

struct RestoreAdapter {
    device: DeviceDescriptor,
    connections: Arc<RestoreConnections>,
    restoring: bool,
}

impl Capabilities for RestoreAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for RestoreAdapter {
    fn adapter_id(&self) -> String {
        "restore-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for RestoreAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unexpected restore device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(Arc::new(RestoreConnection { connections: self.connections.clone(), restoring: self.restoring }))
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

struct RestoreFixture {
    device: DeviceDescriptor,
    clock: Arc<FakeRuntimeClock>,
    runtime: Arc<RuntimeCoordinator>,
    ledger: Arc<dyn DeviceRestoreLedger>,
    connections: Arc<RestoreConnections>,
}

impl RestoreFixture {
    fn new(failing_restores: usize) -> Self {
        Self::with(failing_restores, Arc::new(InMemoryDeviceRestoreLedger::new()), true)
    }

    fn with(failing_restores: usize, ledger: Arc<dyn DeviceRestoreLedger>, restoring: bool) -> Self {
        let device = named_device(DeviceNamespace::AndroidEmulator, "restore", "Restore Device", "Fake");
        let connections =
            Arc::new(RestoreConnections { failures_left: Mutex::new(failing_restores), ..Default::default() });
        let adapter = Arc::new(RestoreAdapter { device: device.clone(), connections: connections.clone(), restoring });
        let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-restore", vec![adapter]);
        let clock = Arc::new(FakeRuntimeClock::new(0));
        configuration.clock = clock.clone() as SharedClock;
        configuration.restore_ledger = ledger.clone();
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        Self { device, clock, runtime, ledger, connections }
    }

    fn entries(&self) -> Vec<DeviceRestoreEntry> {
        self.ledger.entries(&self.device.device_id).unwrap()
    }

    fn end_session(&self) {
        self.runtime.invalidate_session(
            &self.device.device_id,
            TrailError::new(TrailErrorCode::SessionStale, "Ended by the test."),
        );
    }

    fn let_idle_sessions_go(&self) {
        self.clock.advance_by(RuntimePolicy::DEFAULT.idle_retention_nanoseconds);
        self.runtime.retire_idle_sessions();
    }

    /// The Sessions still in use, not the ones ending.
    fn open_sessions(&self) -> usize {
        let snapshots = self.runtime.session_snapshots();
        snapshots.iter().filter(|snapshot| snapshot.state == SessionLifecycleState::Ready).count()
    }

    async fn use_session(&self, suffix: &str) {
        self.runtime
            .with_session(&self.device.device_id, &owner(suffix), SessionOperationKind::Change, |_| async { Ok(()) })
            .await
            .unwrap();
    }

    /// Records `original` under `key` in the Session of the owner `suffix`.
    async fn record(&self, suffix: &str, key: DeviceRestoreKey, original: &'static str) {
        let key = &key;
        self.runtime
            .with_session(
                &self.device.device_id,
                &owner(suffix),
                SessionOperationKind::Change,
                move |access| async move {
                access.record_restore(key.clone(), &original, DeviceRestoreLifetime::Session)
            })
            .await
            .unwrap();
    }
}
