//! Choosing a source, and putting back the one a previous daemon was driving.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use trail_base::{DeviceId, OnDrop, TrailResult, run_to_completion};
use trail_ios_toolchain::IosSimulatorConfiguration;
use trail_logging::LogValue;
use trail_tools::{
    CameraMutationOperation, CameraMutationPayload, CameraRuntimeSnapshot, CameraSourceKind, CameraSourceSelection,
    CameraTransactionDisposition, ToolSessionContext,
};

use crate::camera_diagnostics::{diagnostic, rollback_diagnostic};
use crate::camera_host_catalog::{CameraHostAuthorization, CameraHostCatalog};
use crate::camera_registry::{
    CAMERA_LOG, DeviceTransaction, Entry, IosSimulatorCameraProviderRegistry, camera_geometry, frame_path, lock,
    owner_of, report, sync_capture_demand, tool_snapshot,
};
use crate::camera_runtime::{IosCameraRuntimePhase, IosCameraRuntimePreparation, IosSimulatorCameraRuntime};
use crate::camera_runtime_error::IosCameraRuntimeError;
use crate::camera_runtime_source::IosCameraRuntimeSource;
use crate::hooks_coordinator::IosSimulatorHooksCoordinator;
use crate::hooks_operations::CameraHookProbe;
use crate::hooks_paths::HookOwnerIdentity;

const SET: CameraMutationOperation = CameraMutationOperation::SetSource;

/// Discards a prepared producer when the caller stops waiting before it is committed.
struct Prepared {
    runtime: IosSimulatorCameraRuntime,
    token: Option<IosCameraRuntimePreparation>,
}

impl Drop for Prepared {
    fn drop(&mut self) {
        if let Some(token) = self.token.take()
            && let Ok(handle) = tokio::runtime::Handle::try_current()
        {
            let runtime = self.runtime.clone();
            handle.spawn(async move { runtime.rollback(token).await });
        }
    }
}

impl Prepared {
    fn take(mut self) -> Option<IosCameraRuntimePreparation> {
        self.token.take()
    }
}

/// Everything the second half of a selection works with, owned so it runs to completion.
struct Commit {
    device_id: DeviceId,
    entry: Entry,
    selection: CameraSourceSelection,
    owner: HookOwnerIdentity,
    frame: std::path::PathBuf,
    hooks: IosSimulatorHooksCoordinator,
    preparation: IosCameraRuntimePreparation,
    initial_probe: Option<CameraHookProbe>,
}

impl Commit {
    fn verified_probe(&self) -> Option<&CameraHookProbe> {
        self.initial_probe.as_ref().filter(|probe| probe.verified)
    }

    fn start_immediately(&self) -> bool {
        self.verified_probe()
            .is_some_and(|probe| probe.capture_state == Some(trail_tools::CameraAppCaptureState::Streaming))
    }

    /// The entry of a committed selection.
    fn attached_entry(&self) -> Entry {
        let mut entry = self.entry.clone();
        entry.owner = Some(self.owner.clone());
        entry.application_id = Some(self.selection.application_id.clone());
        entry.process_id = self.verified_probe().and_then(|probe| probe.process_id);
        entry.capture_state = self.verified_probe().and_then(|probe| probe.capture_state);
        entry.hook_configured = true;
        entry
    }
}

async fn prepare(
    entry: &Entry,
    selection: &CameraSourceSelection,
    context: &ToolSessionContext,
    frame: &Path,
) -> Result<Prepared, IosCameraRuntimeError> {
    let geometry = camera_geometry(context).await?;
    let source = IosCameraRuntimeSource::try_from(&selection.source)?;
    let token = entry.runtime.prepare(source, geometry, frame).await?;
    Ok(Prepared { runtime: entry.runtime.clone(), token: Some(token) })
}

impl IosSimulatorCameraProviderRegistry {
    pub(crate) async fn set_source(
        &self,
        selection: &CameraSourceSelection,
        context: &ToolSessionContext,
        configuration: &IosSimulatorConfiguration,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> TrailResult<CameraMutationPayload> {
        let device_id = context.device_id().clone();
        let transaction = self.begin(&device_id).await;

        // A new choice replaces whatever was saved: nothing left to restore.
        lock(&self.0.restore_attempted).insert(device_id.clone());
        let mut entry = self.entry(&device_id);
        let previous = tool_snapshot(&entry, None, None)?;
        let owner = owner_of(context);
        entry.claim_runtime(&owner);
        self.store(&device_id, entry.clone());
        let frame = frame_path(configuration, &device_id);
        let current = entry.runtime.health();

        let current_source = current.source.as_ref().map(IosCameraRuntimeSource::tool_value).transpose()?;
        if current_source.as_ref() == Some(&selection.source)
            && matches!(current.phase, IosCameraRuntimePhase::Running | IosCameraRuntimePhase::Standby)
        {
            if entry.owner.as_ref() == Some(&owner)
                && entry.application_id.as_ref() == Some(&selection.application_id)
                && entry.hook_configured
            {
                let unchanged = CameraTransactionDisposition::Unchanged;
                return Ok(report(SET, unchanged, previous.clone(), previous));
            }
            return self.retarget(entry, selection, &device_id, owner, &frame, previous, hooks).await;
        }

        let prepared = match prepare(&entry, selection, context, &frame).await {
            Ok(prepared) => prepared,
            Err(error) => return Ok(rolled_back(previous, &error, "ios_camera_source_prepare_failed")),
        };
        let activation = hooks
            .activate_camera(device_id.native_identifier(), &owner, &selection.application_id, &frame.to_string_lossy())
            .await;
        if let Err(error) = activation {
            if let Some(token) = prepared.take() {
                entry.runtime.rollback(token).await;
            }
            return Ok(rolled_back(previous, &error.into(), "ios_camera_hook_activation_failed"));
        }

        let mut candidate = entry.clone();
        candidate.owner = Some(owner.clone());
        candidate.application_id = Some(selection.application_id.clone());
        candidate.process_id = None;
        candidate.capture_state = None;
        candidate.hook_configured = true;
        let initial_probe = self.probe_attachment(&candidate, &device_id, hooks, false).await?;
        let Some(preparation) = prepared.take() else {
            return Err(IosCameraRuntimeError::Cancelled.into());
        };
        let commit = Commit {
            device_id,
            entry,
            selection: selection.clone(),
            owner,
            frame,
            hooks: hooks.clone(),
            preparation,
            initial_probe,
        };

        let cancelled = Arc::new(AtomicBool::new(false));
        let flag = cancelled.clone();
        let abandoned = OnDrop::new(move || flag.store(true, Ordering::SeqCst));
        let registry = self.clone();
        let result = run_to_completion(async move {
            let _transaction = transaction;
            registry.commit_source(commit, previous, &cancelled).await
        })
        .await;
        abandoned.disarm();
        result
    }

    async fn commit_source(
        &self,
        commit: Commit,
        previous: CameraRuntimeSnapshot,
        cancelled: &AtomicBool,
    ) -> TrailResult<CameraMutationPayload> {
        let device_id = &commit.device_id;
        let committed =
            commit.entry.runtime.commit_unless(commit.preparation, commit.start_immediately(), cancelled).await;
        let error = match committed {
            Ok(_) => {
                let entry = commit.attached_entry();
                self.sync_watches(device_id, &entry, &commit.hooks);
                self.store(device_id, entry.clone());
                self.persist(&commit.selection, device_id);
                let current = tool_snapshot(&entry, None, commit.initial_probe.as_ref())?;
                return Ok(report(SET, CameraTransactionDisposition::Committed, previous, current));
            }
            Err(error) => error,
        };

        let failure = diagnostic(&error, "ios_camera_source_commit_failed");
        let mut entry = commit.entry.clone();
        if let Err(rollback) = restore_hook(&previous, &commit).await {
            entry.owner = Some(commit.owner.clone());
            entry.application_id = Some(commit.selection.application_id.clone());
            entry.process_id = None;
            entry.hook_configured = true;
            self.store(device_id, entry.clone());
            let current = tool_snapshot(&entry, None, None)?;
            let mut payload = report(SET, CameraTransactionDisposition::RollbackFailed, previous, current);
            payload.report.failure = Some(failure);
            payload.report.rollback_failure = Some(diagnostic(&rollback.into(), "ios_camera_hook_rollback_failed"));
            return Ok(payload);
        }
        entry.owner = previous.application_id.is_some().then(|| commit.owner.clone());
        entry.application_id = previous.application_id.clone();
        entry.process_id = previous.process_id;
        entry.hook_configured = previous.application_id.is_some();
        self.store(device_id, entry.clone());
        if error == IosCameraRuntimeError::Cancelled {
            return Err(error.into());
        }
        let disposition = if matches!(error, IosCameraRuntimeError::RollbackFailed { .. }) {
            CameraTransactionDisposition::RollbackFailed
        } else {
            CameraTransactionDisposition::RolledBack
        };
        let current = tool_snapshot(&entry, None, None)?;
        let mut payload = report(SET, disposition, previous, current);
        payload.report.failure = Some(failure);
        payload.report.rollback_failure = rollback_diagnostic(&error);
        Ok(payload)
    }

    /// The same source already runs: only the hook changes owner or app.
    #[allow(clippy::too_many_arguments)]
    async fn retarget(
        &self,
        mut entry: Entry,
        selection: &CameraSourceSelection,
        device_id: &DeviceId,
        owner: HookOwnerIdentity,
        frame: &Path,
        previous: CameraRuntimeSnapshot,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> TrailResult<CameraMutationPayload> {
        let attached = async {
            hooks
                .activate_camera(
                    device_id.native_identifier(),
                    &owner,
                    &selection.application_id,
                    &frame.to_string_lossy(),
                )
                .await?;
            entry.owner = Some(owner.clone());
            entry.application_id = Some(selection.application_id.clone());
            entry.process_id = None;
            entry.capture_state = None;
            entry.hook_configured = true;
            self.refresh_attachment(&mut entry, device_id, hooks, false).await?;
            sync_capture_demand(&entry).await;
            self.store(device_id, entry.clone());
            self.persist(selection, device_id);
            tool_snapshot(&entry, None, None)
        }
        .await;
        match attached {
            Ok(current) => {
                let disposition = if previous == current {
                    CameraTransactionDisposition::Unchanged
                } else {
                    CameraTransactionDisposition::Committed
                };
                Ok(report(SET, disposition, previous, current))
            }
            Err(error) => Ok(rolled_back(previous, &error.into(), "ios_camera_hook_activation_failed")),
        }
    }

    /// Puts back the source a previous daemon was driving. The saved choice is the person's intent:
    /// the device is open (this runs under a Session), so the host producer is started again and
    /// the hook configured again. What is NOT restored is "the app is attached": that is derived
    /// again from the handshake and the live process.
    ///
    /// Best effort: a source that cannot start leaves the device off with the choice still saved
    /// (and the cause in the debug log); it is tried once per daemon, and a new choice replaces it.
    pub(crate) async fn restore_if_needed(
        &self,
        transaction: &DeviceTransaction,
        context: &ToolSessionContext,
        configuration: &IosSimulatorConfiguration,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> TrailResult<()> {
        let device_id = context.device_id();
        let Some(selections) = &self.0.selections else { return Ok(()) };
        if !lock(&self.0.restore_attempted).insert(device_id.clone()) {
            return Ok(());
        }
        // A caller that stops waiting leaves the restore still to be tried.
        let registry = self.clone();
        let abandoned_device = device_id.clone();
        let abandoned = OnDrop::new(move || {
            lock(&registry.0.restore_attempted).remove(&abandoned_device);
        });
        let saved = selections.load(device_id);
        let restored = self.restore(transaction, saved, context, configuration, hooks).await;
        abandoned.disarm();
        restored
    }

    async fn restore(
        &self,
        transaction: &DeviceTransaction,
        saved: TrailResult<Option<CameraSourceSelection>>,
        context: &ToolSessionContext,
        configuration: &IosSimulatorConfiguration,
        hooks: &IosSimulatorHooksCoordinator,
    ) -> TrailResult<()> {
        let device_id = context.device_id();
        let selection = match saved {
            Ok(Some(selection)) => selection,
            Ok(None) => return Ok(()),
            Err(error) => {
                CAMERA_LOG.debug(
                    "Saved Camera selection could not be read",
                    &[("device", LogValue::private(device_id.as_str())), ("error.type", LogValue::error_type(&error))],
                );
                return Ok(());
            }
        };
        let mut entry = self.entry(device_id);
        if entry.application_id.is_some()
            || entry.hook_configured
            || entry.runtime.health().phase != IosCameraRuntimePhase::Off
        {
            return Ok(());
        }

        // Restoring is not the person asking: a saved webcam choice never shows the macOS camera
        // prompt on its own. Without the grant the choice stays saved and the camera stays off
        // until they choose a source again.
        if selection.source.kind == CameraSourceKind::Webcam
            && CameraHostCatalog::authorization() != CameraHostAuthorization::Authorized
        {
            CAMERA_LOG.debug(
                "Saved webcam selection not restored without the Mac camera grant",
                &[
                    ("device", LogValue::private(device_id.as_str())),
                    ("authorization", LogValue::private(CameraHostCatalog::authorization().as_str())),
                ],
            );
            return Ok(());
        }

        let owner = owner_of(context);
        let frame = frame_path(configuration, device_id);
        let prepared = match prepare(&entry, &selection, context, &frame).await {
            Ok(prepared) => prepared,
            Err(error) => {
                restore_failure("prepare", device_id, error.type_name());
                return Ok(());
            }
        };
        let activation = hooks
            .activate_camera(device_id.native_identifier(), &owner, &selection.application_id, &frame.to_string_lossy())
            .await;
        if let Err(error) = activation {
            if let Some(token) = prepared.take() {
                entry.runtime.rollback(token).await;
            }
            restore_failure("hook activation", device_id, IosCameraRuntimeError::from(error).type_name());
            return Ok(());
        }
        let mut candidate = entry.clone();
        candidate.owner = Some(owner.clone());
        candidate.application_id = Some(selection.application_id.clone());
        candidate.hook_configured = true;
        let initial_probe = self.probe_attachment(&candidate, device_id, hooks, false).await?;
        let Some(preparation) = prepared.take() else { return Ok(()) };
        entry.claim_runtime(&owner);
        let commit = Commit {
            device_id: device_id.clone(),
            entry,
            selection,
            owner,
            frame,
            hooks: hooks.clone(),
            preparation,
            initial_probe,
        };
        let cancelled = Arc::new(AtomicBool::new(false));
        let flag = cancelled.clone();
        let abandoned = OnDrop::new(move || flag.store(true, Ordering::SeqCst));
        let (registry, transaction) = (self.clone(), transaction.clone());
        run_to_completion(async move {
            let _transaction = transaction;
            registry.commit_restore(commit, &cancelled).await;
        })
        .await;
        abandoned.disarm();
        Ok(())
    }

    async fn commit_restore(&self, commit: Commit, cancelled: &AtomicBool) {
        let device_id = &commit.device_id;
        let committed =
            commit.entry.runtime.commit_unless(commit.preparation, commit.start_immediately(), cancelled).await;
        if let Err(error) = committed {
            let deactivated = commit.hooks.deactivate_camera(device_id.native_identifier(), &commit.owner).await;
            if let Err(rollback) = deactivated {
                restore_failure("hook rollback", device_id, IosCameraRuntimeError::from(rollback).type_name());
            }
            restore_failure("commit", device_id, error.type_name());
            return;
        }
        let entry = commit.attached_entry();
        self.sync_watches(device_id, &entry, &commit.hooks);
        self.store(device_id, entry);
    }
}

async fn restore_hook(previous: &CameraRuntimeSnapshot, commit: &Commit) -> TrailResult<()> {
    let native_identifier = commit.device_id.native_identifier();
    match &previous.application_id {
        Some(application_id) => commit
            .hooks
            .activate_camera(native_identifier, &commit.owner, application_id, &commit.frame.to_string_lossy())
            .await
            .map(|_| ()),
        None => commit.hooks.deactivate_camera(native_identifier, &commit.owner).await,
    }
}

fn rolled_back(previous: CameraRuntimeSnapshot, error: &IosCameraRuntimeError, code: &str) -> CameraMutationPayload {
    let mut payload = report(SET, CameraTransactionDisposition::RolledBack, previous.clone(), previous);
    payload.report.failure = Some(diagnostic(error, code));
    payload
}

fn restore_failure(step: &'static str, device_id: &DeviceId, error_type: &'static str) {
    CAMERA_LOG.debug(
        "Saved Camera selection could not be restored",
        &[
            ("device", LogValue::private(device_id.as_str())),
            ("step", LogValue::public(step)),
            ("error.type", LogValue::public(error_type)),
        ],
    );
}
