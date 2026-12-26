//! The Camera state of every Simulator: one runtime per device, the Session that owns its hook and
//! which app process has it loaded.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use tokio::sync::OwnedMutexGuard;
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::IosSimulatorConfiguration;
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    CameraActivationConfirmationPayload, CameraAppCaptureState, CameraCodesPayload, CameraMutationOperation,
    CameraMutationPayload, CameraPreviewPayload, CameraPreviewRequest, CameraRuntimeHealthPayload,
    CameraRuntimeSnapshot, CameraRuntimeState, CameraTransactionDisposition, CameraTransactionReport,
    ToolSessionContext,
};

use crate::camera_diagnostics::{diagnostic, producer_failed_diagnostic};
use crate::camera_frame_composer::CameraPixelGeometry;
use crate::camera_frame_producer::CameraProducerHealth;
use crate::camera_runtime::{IosCameraRuntimePhase, IosCameraRuntimeSnapshot, IosSimulatorCameraRuntime};
use crate::camera_runtime_error::IosCameraRuntimeError;
use crate::camera_selection_store::IosSimulatorCameraSelectionStore;
use crate::camera_watchers::{
    CameraWatch, IosCameraDirectoryWatching, IosCameraProcessExitWatching, KqueueCameraDirectoryWatcher,
    KqueueCameraProcessExitWatcher,
};
use crate::hooks_coordinator::IosSimulatorHooksCoordinator;
use crate::hooks_operations::CameraHookProbe;
use crate::hooks_paths::{HookOwnerIdentity, IosSimulatorHooksPaths};

pub(crate) static CAMERA_LOG: Logger = Logger::new(Area::Ios, "camera");

pub type IosSimulatorCameraRuntimeFactory = Arc<dyn Fn(&DeviceId) -> IosSimulatorCameraRuntime + Send + Sync>;

const SUPERSEDED_RUNTIME_OWNER_LIMIT: usize = 16;

#[derive(Clone)]
pub(crate) struct Entry {
    pub runtime: IosSimulatorCameraRuntime,
    pub owner: Option<HookOwnerIdentity>,
    pub application_id: Option<String>,
    pub process_id: Option<i64>,
    pub capture_state: Option<CameraAppCaptureState>,
    pub hook_configured: bool,
    /// The Session that last started this runtime's producer.
    runtime_owner: Option<HookOwnerIdentity>,
    /// Sessions whose producer a later Session replaced: a release they still send is stale, since
    /// it would stop the newer Session's producer (a lease released late, after its device stopped
    /// or rebooted).
    superseded_runtime_owners: Vec<HookOwnerIdentity>,
}

impl Entry {
    fn new(runtime: IosSimulatorCameraRuntime) -> Self {
        Self {
            runtime,
            owner: None,
            application_id: None,
            process_id: None,
            capture_state: None,
            hook_configured: false,
            runtime_owner: None,
            superseded_runtime_owners: Vec::new(),
        }
    }

    pub(crate) fn claim_runtime(&mut self, owner: &HookOwnerIdentity) {
        if let Some(current) = &self.runtime_owner
            && current != owner
            && !self.superseded_runtime_owners.contains(current)
        {
            self.superseded_runtime_owners.push(current.clone());
            let excess = self.superseded_runtime_owners.len().saturating_sub(SUPERSEDED_RUNTIME_OWNER_LIMIT);
            self.superseded_runtime_owners.drain(..excess);
        }
        self.superseded_runtime_owners.retain(|superseded| superseded != owner);
        self.runtime_owner = Some(owner.clone());
    }
}

#[derive(Default)]
struct Watches {
    /// One exit watch per device, on the app process the hook handshake proved.
    exits: HashMap<DeviceId, (i64, CameraWatch)>,
    /// One directory watch per device hooks directory, waking on handshake and capture writes.
    directories: HashMap<DeviceId, (PathBuf, CameraWatch)>,
}

/// Held while a Camera operation of one device runs.
pub(crate) type DeviceTransaction = Arc<OwnedMutexGuard<()>>;

pub(crate) struct Registry {
    entries: Mutex<HashMap<DeviceId, Entry>>,
    transactions: Mutex<HashMap<DeviceId, Arc<tokio::sync::Mutex<()>>>>,
    /// Devices whose saved selection this daemon already tried to restore: the saved choice is read
    /// once per device, so a source that cannot start (webcam unplugged) is not retried on every
    /// read. A new choice or a clear is an intent of its own and also counts as attempted.
    pub(crate) restore_attempted: Mutex<HashSet<DeviceId>>,
    watches: Mutex<Watches>,
    make_runtime: IosSimulatorCameraRuntimeFactory,
    pub(crate) selections: Option<IosSimulatorCameraSelectionStore>,
    process_exit: Arc<dyn IosCameraProcessExitWatching>,
    directory_watcher: Arc<dyn IosCameraDirectoryWatching>,
}

/// Clones share the same devices.
#[derive(Clone)]
pub(crate) struct IosSimulatorCameraProviderRegistry(pub(crate) Arc<Registry>);

pub(crate) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) fn off_snapshot() -> CameraRuntimeSnapshot {
    CameraRuntimeSnapshot::new(CameraRuntimeState::Off)
}

pub(crate) fn report(
    operation: CameraMutationOperation,
    disposition: CameraTransactionDisposition,
    previous: CameraRuntimeSnapshot,
    current: CameraRuntimeSnapshot,
) -> CameraMutationPayload {
    CameraMutationPayload {
        report: CameraTransactionReport {
            operation,
            disposition,
            previous,
            current,
            failure: None,
            rollback_failure: None,
        },
    }
}

pub(crate) fn owner_of(context: &ToolSessionContext) -> HookOwnerIdentity {
    HookOwnerIdentity::new(context.session_id(), context.generation())
}

pub(crate) fn frame_path(configuration: &IosSimulatorConfiguration, device_id: &DeviceId) -> PathBuf {
    IosSimulatorHooksPaths::new(configuration, device_id.native_identifier()).directory.join("camera.frame")
}

pub(crate) async fn camera_geometry(
    context: &ToolSessionContext,
) -> Result<CameraPixelGeometry, IosCameraRuntimeError> {
    let screen = context.access.screen_geometry().await?;
    let viewport = screen.geometry.viewport_in_screen_points;
    let scale = screen.geometry.scale;
    let (width, height) = match screen.geometry.pixel_size {
        Some(size) => (size.width, size.height),
        None => ((viewport.width * scale).round() as i64, (viewport.height * scale).round() as i64),
    };
    Ok(CameraPixelGeometry::camera_sensor(width, height, width.max(height))?)
}

/// The producer lifecycle of `entry` as the tool reports it: active only with a proven hook.
pub(crate) fn tool_snapshot(
    entry: &Entry,
    provided: Option<&IosCameraRuntimeSnapshot>,
    probe: Option<&CameraHookProbe>,
) -> TrailResult<CameraRuntimeSnapshot> {
    let health;
    let internal = match provided {
        Some(snapshot) => snapshot,
        None => {
            health = entry.runtime.health();
            &health
        }
    };
    let attached = probe.map_or(entry.process_id.is_some(), |probe| probe.verified);
    let state = match internal.phase {
        IosCameraRuntimePhase::Off => CameraRuntimeState::Off,
        IosCameraRuntimePhase::Failed => CameraRuntimeState::Failed,
        IosCameraRuntimePhase::Standby | IosCameraRuntimePhase::Running if entry.hook_configured && attached => {
            CameraRuntimeState::Active
        }
        _ => CameraRuntimeState::Pending,
    };
    let source = internal.source.as_ref().map(|source| source.tool_value()).transpose()?;
    let mut snapshot = CameraRuntimeSnapshot::new(state);
    snapshot.diagnostic = crate::camera_diagnostics::runtime_diagnostic(
        internal.diagnostic.as_deref(),
        state == CameraRuntimeState::Pending && entry.hook_configured,
        entry.application_id.as_deref(),
    );
    snapshot.application_id = entry.application_id.clone();
    match state {
        CameraRuntimeState::Active => {
            snapshot.capture_state = probe
                .and_then(|probe| probe.capture_state)
                .or(entry.capture_state)
                .or(Some(CameraAppCaptureState::Waiting));
            snapshot.active_source = source;
            snapshot.process_id = probe.and_then(|probe| probe.process_id).or(entry.process_id);
        }
        CameraRuntimeState::Pending | CameraRuntimeState::Failed => snapshot.pending_source = source,
        CameraRuntimeState::Off => {}
    }
    Ok(snapshot)
}

/// Healthy when the producer runs (or rests on purpose in standby or released) and a configured
/// hook is active. A producer that failed on its own says why (over the relaunch hint), unless the
/// runtime carries its own diagnostic (a failed replacement or restart).
fn health_payload(
    entry: &Entry,
    internal: &IosCameraRuntimeSnapshot,
    mut runtime: CameraRuntimeSnapshot,
) -> CameraRuntimeHealthPayload {
    let producer_healthy = match internal.health {
        CameraProducerHealth::Idle => matches!(
            internal.phase,
            IosCameraRuntimePhase::Off | IosCameraRuntimePhase::Released | IosCameraRuntimePhase::Standby
        ),
        CameraProducerHealth::Running { .. } => true,
        CameraProducerHealth::Failed(_) => false,
    };
    let hook_healthy = !entry.hook_configured || runtime.state == CameraRuntimeState::Active;
    if let CameraProducerHealth::Failed(message) = &internal.health
        && internal.diagnostic.is_none()
    {
        runtime.diagnostic = Some(producer_failed_diagnostic(message));
    }
    CameraRuntimeHealthPayload { healthy: producer_healthy && hook_healthy, runtime }
}

pub(crate) async fn sync_capture_demand(entry: &Entry) -> IosCameraRuntimeSnapshot {
    let demanded = entry.hook_configured
        && entry.process_id.is_some()
        && entry.capture_state == Some(CameraAppCaptureState::Streaming);
    entry.runtime.set_capture_demanded(demanded).await
}

impl IosSimulatorCameraProviderRegistry {
    /// Without `selections` the choice is kept in memory only.
    pub(crate) fn new(
        make_runtime: IosSimulatorCameraRuntimeFactory,
        selections: Option<IosSimulatorCameraSelectionStore>,
    ) -> Self {
        Self::with_watchers(
            make_runtime,
            selections,
            Arc::new(KqueueCameraProcessExitWatcher),
            Arc::new(KqueueCameraDirectoryWatcher),
        )
    }

    pub(crate) fn with_watchers(
        make_runtime: IosSimulatorCameraRuntimeFactory,
        selections: Option<IosSimulatorCameraSelectionStore>,
        process_exit: Arc<dyn IosCameraProcessExitWatching>,
        directory_watcher: Arc<dyn IosCameraDirectoryWatching>,
    ) -> Self {
        Self(Arc::new(Registry {
            entries: Mutex::default(),
            transactions: Mutex::default(),
            restore_attempted: Mutex::default(),
            watches: Mutex::default(),
            make_runtime,
            selections,
            process_exit,
            directory_watcher,
        }))
    }

    /// One Camera operation per device at a time.
    pub(crate) async fn begin(&self, device_id: &DeviceId) -> DeviceTransaction {
        let transaction = lock(&self.0.transactions).entry(device_id.clone()).or_default().clone();
        Arc::new(transaction.lock_owned().await)
    }

    pub(crate) fn existing(&self, device_id: &DeviceId) -> Option<Entry> {
        lock(&self.0.entries).get(device_id).cloned()
    }

    pub(crate) fn entry(&self, device_id: &DeviceId) -> Entry {
        lock(&self.0.entries)
            .entry(device_id.clone())
            .or_insert_with(|| Entry::new((self.0.make_runtime)(device_id)))
            .clone()
    }

    pub(crate) fn store(&self, device_id: &DeviceId, entry: Entry) {
        lock(&self.0.entries).insert(device_id.clone(), entry);
    }

    pub(crate) async fn snapshot(
        &self,
        context: &ToolSessionContext,
        configuration: &IosSimulatorConfiguration,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> TrailResult<CameraRuntimeSnapshot> {
        let device_id = context.device_id();
        let transaction = self.begin(device_id).await;
        self.restore_if_needed(&transaction, context, configuration, hooks).await?;
        let Some(mut entry) = self.existing(device_id) else { return Ok(off_snapshot()) };
        self.refresh_attachment(&mut entry, device_id, hooks, false).await?;
        sync_capture_demand(&entry).await;
        self.store(device_id, entry.clone());
        tool_snapshot(&entry, None, None)
    }

    pub(crate) async fn preview(
        &self,
        request: CameraPreviewRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload> {
        let device_id = context.device_id();
        let _transaction = self.begin(device_id).await;
        let Some(entry) = self.existing(device_id) else { return Ok(CameraPreviewPayload { frame: None }) };
        Ok(CameraPreviewPayload { frame: entry.runtime.preview(request).await? })
    }

    pub(crate) async fn read_codes(&self, context: &ToolSessionContext) -> TrailResult<CameraCodesPayload> {
        let device_id = context.device_id();
        let _transaction = self.begin(device_id).await;
        let Some(entry) = self.existing(device_id) else { return CameraCodesPayload::new(None) };
        CameraCodesPayload::new(entry.runtime.read_codes().await?)
    }

    pub(crate) async fn clear(
        &self,
        context: &ToolSessionContext,
        configuration: &IosSimulatorConfiguration,
        hooks: &IosSimulatorHooksCoordinator,
        keeping_selection: bool,
    ) -> TrailResult<CameraMutationPayload> {
        let device_id = context.device_id();
        let transaction = self.begin(device_id).await;
        // A saved source a restarted daemon has not restored yet is cleared like a live one: its
        // hook is switched off, not left configured behind an empty registry.
        self.restore_if_needed(&transaction, context, configuration, hooks).await?;
        let operation = CameraMutationOperation::Clear;
        let Some(mut entry) = self.existing(device_id) else {
            if !keeping_selection {
                self.forget_selection(device_id);
            }
            return Ok(report(operation, CameraTransactionDisposition::Unchanged, off_snapshot(), off_snapshot()));
        };

        let previous = tool_snapshot(&entry, None, None)?;
        if entry.hook_configured
            && let Some(application_id) = entry.application_id.clone()
        {
            let owner = owner_of(context);
            let cleared = async {
                self.take_over_hook(&mut entry, device_id, &owner, &application_id, configuration, hooks).await?;
                hooks.deactivate_camera(device_id.native_identifier(), &owner).await
            }
            .await;
            if let Err(error) = cleared {
                let mut payload =
                    report(operation, CameraTransactionDisposition::RolledBack, previous.clone(), previous);
                payload.report.failure = Some(diagnostic(&error.into(), "ios_camera_hook_clear_failed"));
                return Ok(payload);
            }
        }
        entry.runtime.clear().await;
        entry.owner = None;
        entry.application_id = None;
        entry.process_id = None;
        entry.capture_state = None;
        entry.hook_configured = false;
        self.store(device_id, entry);
        {
            let mut watches = lock(&self.0.watches);
            watches.exits.remove(device_id);
            watches.directories.remove(device_id);
        }
        if !keeping_selection {
            self.forget_selection(device_id);
        }
        let disposition = if previous.state == CameraRuntimeState::Off {
            CameraTransactionDisposition::Unchanged
        } else {
            CameraTransactionDisposition::Committed
        };
        Ok(report(operation, disposition, previous, off_snapshot()))
    }

    pub(crate) async fn restart(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let device_id = context.device_id();
        let _transaction = self.begin(device_id).await;
        let mut entry = self.entry(device_id);
        entry.claim_runtime(&owner_of(context));
        self.store(device_id, entry.clone());
        let previous = tool_snapshot(&entry, None, None)?;
        let operation = CameraMutationOperation::RestartRuntime;
        match entry.runtime.restart().await {
            Ok(_) => {
                let disposition = if previous.state == CameraRuntimeState::Off {
                    CameraTransactionDisposition::Unchanged
                } else {
                    CameraTransactionDisposition::Committed
                };
                Ok(report(operation, disposition, previous, tool_snapshot(&entry, None, None)?))
            }
            Err(error) => {
                let current = tool_snapshot(&entry, None, None)?;
                let mut payload = report(operation, CameraTransactionDisposition::RollbackFailed, previous, current);
                payload.report.failure = Some(diagnostic(&error, "ios_camera_runtime_restart_failed"));
                payload.report.rollback_failure = Some(trail_device::SafeDiagnostic::new(
                    "ios_camera_runtime_restore_failed",
                    "The retained Camera producer could not be resumed.",
                    Vec::new(),
                ));
                Ok(payload)
            }
        }
    }

    pub(crate) async fn release(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let device_id = context.device_id();
        let _transaction = self.begin(device_id).await;
        let entry = self.entry(device_id);
        // The entry is per device and outlives Sessions: a release from a Session whose producer
        // another Session replaced would stop the newer one.
        if entry.superseded_runtime_owners.contains(&owner_of(context)) {
            return Err(TrailError::new(
                TrailErrorCode::SessionStale,
                "The Camera release targets a producer another Session replaced.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        let previous = tool_snapshot(&entry, None, None)?;
        entry.runtime.release().await;
        let current = tool_snapshot(&entry, None, None)?;
        let disposition = if previous.state == CameraRuntimeState::Off {
            CameraTransactionDisposition::Unchanged
        } else {
            CameraTransactionDisposition::Committed
        };
        Ok(report(CameraMutationOperation::ReleaseRuntime, disposition, previous, current))
    }

    pub(crate) async fn health(
        &self,
        context: &ToolSessionContext,
        configuration: &IosSimulatorConfiguration,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> TrailResult<CameraRuntimeHealthPayload> {
        let device_id = context.device_id();
        let transaction = self.begin(device_id).await;
        self.restore_if_needed(&transaction, context, configuration, hooks).await?;
        let Some(mut entry) = self.existing(device_id) else {
            return Ok(CameraRuntimeHealthPayload { healthy: true, runtime: off_snapshot() });
        };
        let mut internal = entry.runtime.health();
        let mut probe = None;
        if entry.hook_configured
            && matches!(internal.phase, IosCameraRuntimePhase::Running | IosCameraRuntimePhase::Standby)
        {
            if let Some(application_id) = entry.application_id.clone() {
                let owner = owner_of(context);
                self.take_over_hook(&mut entry, device_id, &owner, &application_id, configuration, hooks).await?;
            }
            probe = self.refresh_attachment(&mut entry, device_id, hooks, true).await?;
            internal = sync_capture_demand(&entry).await;
            self.store(device_id, entry.clone());
        }
        let runtime = tool_snapshot(&entry, Some(&internal), probe.as_ref())?;
        Ok(health_payload(&entry, &internal, runtime))
    }

    /// Signals the device producer's own changes. The entry and its runtime live as long as this
    /// registry, so the signal outlives a source swap.
    pub(crate) fn producer_health_signals(&self, device_id: &DeviceId) -> EventStream<()> {
        self.entry(device_id).runtime.health_changes()
    }

    /// What `health` reports, without the guest hook probe: the producer's verdict with the hook
    /// state the last operation left. No device I/O, so a producer event never costs a round trip.
    pub(crate) async fn producer_health(
        &self,
        device_id: &DeviceId,
        hooks: Option<&IosSimulatorHooksCoordinator>,
    ) -> TrailResult<CameraRuntimeHealthPayload> {
        let _transaction = self.begin(device_id).await;
        let Some(mut entry) = self.existing(device_id) else {
            return Ok(CameraRuntimeHealthPayload { healthy: true, runtime: off_snapshot() });
        };
        // Reading the handshake file and the process table is not a device round trip: a changed
        // app process (the signal this read answers) must reach the state it reports.
        if let Some(hooks) = hooks {
            self.refresh_attachment(&mut entry, device_id, hooks, false).await?;
            sync_capture_demand(&entry).await;
            self.store(device_id, entry.clone());
        }
        let internal = entry.runtime.health();
        let runtime = tool_snapshot(&entry, Some(&internal), None)?;
        Ok(health_payload(&entry, &internal, runtime))
    }

    pub(crate) async fn confirm(
        &self,
        context: &ToolSessionContext,
        configuration: &IosSimulatorConfiguration,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> TrailResult<CameraActivationConfirmationPayload> {
        let device_id = context.device_id();
        let transaction = self.begin(device_id).await;
        self.restore_if_needed(&transaction, context, configuration, hooks).await?;
        let existing = self.existing(device_id);
        let attachable = existing
            .clone()
            .filter(|entry| entry.hook_configured)
            .and_then(|entry| entry.application_id.clone().map(|application_id| (entry, application_id)));
        let Some((mut entry, application_id)) = attachable else {
            let runtime = match existing {
                Some(entry) => tool_snapshot(&entry, None, None)?,
                None => off_snapshot(),
            };
            return Ok(CameraActivationConfirmationPayload { confirmed: false, runtime });
        };

        let owner = owner_of(context);
        self.take_over_hook(&mut entry, device_id, &owner, &application_id, configuration, hooks).await?;
        let probe = self.refresh_attachment(&mut entry, device_id, hooks, true).await?;
        sync_capture_demand(&entry).await;
        self.store(device_id, entry.clone());
        Ok(CameraActivationConfirmationPayload {
            confirmed: probe.as_ref().is_some_and(|probe| probe.verified),
            runtime: tool_snapshot(&entry, None, probe.as_ref())?,
        })
    }

    /// Configures the hook again when it belongs to an earlier Session.
    async fn take_over_hook(
        &self,
        entry: &mut Entry,
        device_id: &DeviceId,
        owner: &HookOwnerIdentity,
        application_id: &str,
        configuration: &IosSimulatorConfiguration,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> TrailResult<()> {
        if entry.owner.as_ref() == Some(owner) {
            return Ok(());
        }
        let frame = frame_path(configuration, device_id);
        hooks.activate_camera(device_id.native_identifier(), owner, application_id, &frame.to_string_lossy()).await?;
        entry.owner = Some(owner.clone());
        self.store(device_id, entry.clone());
        Ok(())
    }

    /// The saved choice is secondary to the live one: a failed write is logged, not surfaced as a
    /// failed selection (the source is already driving the app).
    pub(crate) fn persist(&self, selection: &trail_tools::CameraSourceSelection, device_id: &DeviceId) {
        if let Some(selections) = &self.0.selections
            && let Err(error) = selections.save(selection, device_id)
        {
            selection_failure("Camera selection could not be saved", device_id, &error);
        }
    }

    fn forget_selection(&self, device_id: &DeviceId) {
        if let Some(selections) = &self.0.selections
            && let Err(error) = selections.remove(device_id)
        {
            selection_failure("Saved Camera selection could not be removed", device_id, &error);
        }
    }

    /// Re-derives, from the hook handshake and the live process, which app process (if any) has
    /// the hook loaded, and keeps `entry.process_id` equal to that answer. A process id remembered
    /// from an earlier confirmation is never trusted on its own: the app may have been closed or
    /// relaunched outside Trail, or another app became the target. Also arms the watches that tell
    /// observers when that answer may have changed.
    pub(crate) async fn refresh_attachment(
        &self,
        entry: &mut Entry,
        device_id: &DeviceId,
        hooks: &IosSimulatorHooksCoordinator,
        strict: bool,
    ) -> TrailResult<Option<CameraHookProbe>> {
        let probe = if entry.hook_configured && entry.owner.is_some() && entry.application_id.is_some() {
            self.probe_attachment(entry, device_id, hooks, strict).await?
        } else {
            None
        };
        let verified = probe.as_ref().filter(|probe| probe.verified);
        entry.process_id = verified.and_then(|probe| probe.process_id);
        entry.capture_state = verified.and_then(|probe| probe.capture_state);
        self.sync_watches(device_id, entry, hooks);
        Ok(probe)
    }

    pub(crate) async fn probe_attachment(
        &self,
        entry: &Entry,
        device_id: &DeviceId,
        hooks: &IosSimulatorHooksCoordinator,
        strict: bool,
    ) -> TrailResult<Option<CameraHookProbe>> {
        let (Some(owner), Some(application_id)) = (&entry.owner, &entry.application_id) else {
            return Ok(Some(CameraHookProbe::unverified("camera-hook-not-configured")));
        };
        match hooks.probe_camera(device_id.native_identifier(), owner, application_id, None).await {
            Ok(probe) => Ok(Some(probe)),
            Err(error) if strict => Err(error),
            Err(error) => {
                CAMERA_LOG.debug(
                    "Camera hook probe failed; the app is reported as not attached",
                    &[("device", LogValue::private(device_id.as_str())), ("error.type", LogValue::error_type(&error))],
                );
                Ok(None)
            }
        }
    }

    pub(crate) fn sync_watches(&self, device_id: &DeviceId, entry: &Entry, hooks: &IosSimulatorHooksCoordinator) {
        let mut watches = lock(&self.0.watches);
        let watched = watches.exits.get(device_id).map(|(process_id, _)| *process_id);
        if watched.is_none() || watched != entry.process_id {
            watches.exits.remove(device_id);
            if let Some(process_id) = entry.process_id {
                let reconcile = self.reconciliation(device_id, hooks);
                let handle = self.0.process_exit.watch(process_id, Box::new(move || reconcile()));
                watches.exits.insert(device_id.clone(), (process_id, handle));
            }
        }
        if !entry.hook_configured {
            watches.directories.remove(device_id);
            return;
        }
        let directory = hooks.camera_hooks_directory(device_id.native_identifier());
        if watches.directories.get(device_id).is_some_and(|(current, _)| *current == directory) {
            return;
        }
        watches.directories.remove(device_id);
        if let Some(handle) = self.0.directory_watcher.watch(&directory, self.reconciliation(device_id, hooks)) {
            watches.directories.insert(device_id.clone(), (directory, handle));
        }
    }

    /// What a watch calls: a reconciliation of its own, so dropping the watch does not stop it.
    fn reconciliation(
        &self,
        device_id: &DeviceId,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> Arc<dyn Fn() + Send + Sync> {
        let registry: Weak<Registry> = Arc::downgrade(&self.0);
        let (device_id, hooks) = (device_id.clone(), hooks.clone());
        let runtime = tokio::runtime::Handle::current();
        Arc::new(move || {
            let Some(registry) = registry.upgrade() else { return };
            let registry = IosSimulatorCameraProviderRegistry(registry);
            let (device_id, hooks) = (device_id.clone(), hooks.clone());
            runtime.spawn(async move { registry.reconcile_hook_state(&device_id, &hooks).await });
        })
    }

    /// Reads the guest hook handshake and capture state again when the hooks directory changes or
    /// the app exits, starts or stops the live producer to follow the app, and signals observers.
    async fn reconcile_hook_state(&self, device_id: &DeviceId, hooks: &IosSimulatorHooksCoordinator) {
        let _transaction = self.begin(device_id).await;
        let Some(mut entry) = self.existing(device_id).filter(|entry| entry.hook_configured) else { return };
        let previous = (entry.process_id, entry.capture_state);
        let before = entry.runtime.health();
        if let Err(error) = self.refresh_attachment(&mut entry, device_id, hooks, false).await {
            CAMERA_LOG.debug(
                "Camera hook reconciliation failed to refresh attachment",
                &[("device", LogValue::private(device_id.as_str())), ("error.type", LogValue::error_type(&error))],
            );
            return;
        }
        let after = sync_capture_demand(&entry).await;
        self.store(device_id, entry.clone());
        if (entry.process_id, entry.capture_state) != previous || after.phase != before.phase {
            entry.runtime.signal_external_change();
        }
    }
}

fn selection_failure(message: &'static str, device_id: &DeviceId, error: &TrailError) {
    CAMERA_LOG.debug(
        message,
        &[("device", LogValue::private(device_id.as_str())), ("error.type", LogValue::error_type(error))],
    );
}
