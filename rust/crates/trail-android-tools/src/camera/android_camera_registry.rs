//! The Android Camera source, read from the device every time: the Emulator's environment scene is
//! the truth, and Trail's saved selection only adds what the scene cannot hold (the original image
//! path, fit and app).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use serde::{Deserialize, Serialize};
use trail_android_control::AndroidEmulatorHostCamera;
use trail_android_emulator::{AndroidEmulatorCameraScene, AndroidEmulatorConfiguration};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_host::paths::{TrailPaths, standardized};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    CameraActivationConfirmationPayload, CameraApplyTiming, CameraCapabilityDescription, CameraColdBootPolicy,
    CameraFrameGeometry, CameraFrameGeometrySource, CameraFrameRect, CameraMutationOperation, CameraMutationPayload,
    CameraPreviewFormat, CameraPreviewFrame, CameraPreviewOrigin, CameraPreviewPayload, CameraPreviewRequest,
    CameraRuntimeHealthPayload, CameraRuntimeSnapshot, CameraRuntimeState, CameraSource, CameraSourceFit,
    CameraSourceKind, CameraSourceSelection, CameraSurfaceCoverage, CameraTransactionDisposition,
    CameraTransactionReport, HostCameraInventory, ToolSessionContext,
};

use super::android_camera_storage::{stable_key, write_atomically};
use super::{AndroidCameraPng, AndroidCameraStorage, AndroidCameraVideoPreparing, AndroidCameraVideoUnavailable};
use crate::emulator::{AndroidCameraEmulatorLocating, AndroidCameraEmulatorTarget};

static LOG: Logger = Logger::new(Area::Android, "camera");

/// The sources whose fit Trail bakes into what the Emulator reads.
const FIT_SOURCES: [CameraSourceKind; 2] = [CameraSourceKind::Image, CameraSourceKind::Video];

/// The boot flag a Trail cold boot adds; restarting the device from Trail applies it.
fn required_flag() -> String {
    format!("-camera-back {}", AndroidEmulatorCameraScene::CAMERA_BACK_VALUE)
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Owner {
    session_id: String,
    generation: u64,
}

struct Grounded {
    target: AndroidCameraEmulatorTarget,
    /// The scene this boot shows (live), or the one the next Trail boot will show (staged).
    scene: AndroidEmulatorCameraScene,
    snapshot: CameraRuntimeSnapshot,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ResolvedSource {
    source: CameraSource,
    application_id: Option<String>,
}

#[derive(Clone)]
pub struct AndroidCameraRegistry {
    storage: AndroidCameraStorage,
    selections: AndroidCameraSelectionStore,
    locator: Arc<dyn AndroidCameraEmulatorLocating>,
    host_camera_inventory: Option<Arc<dyn HostCameraInventory>>,
    video_preparer: Arc<dyn AndroidCameraVideoPreparing>,
    owners: Arc<Mutex<HashMap<DeviceId, Owner>>>,
}

impl AndroidCameraRegistry {
    pub fn new(configuration: &AndroidEmulatorConfiguration, locator: Arc<dyn AndroidCameraEmulatorLocating>) -> Self {
        Self::with_storage(AndroidCameraStorage::new(&configuration.data_directory), locator)
    }

    pub fn with_storage(storage: AndroidCameraStorage, locator: Arc<dyn AndroidCameraEmulatorLocating>) -> Self {
        Self {
            selections: AndroidCameraSelectionStore::new(&storage.data_directory),
            storage,
            locator,
            host_camera_inventory: None,
            video_preparer: Arc::new(AndroidCameraVideoUnavailable),
            owners: Arc::default(),
        }
    }

    pub fn host_camera_inventory(mut self, inventory: Option<Arc<dyn HostCameraInventory>>) -> Self {
        self.host_camera_inventory = inventory;
        self
    }

    pub fn video_preparer(mut self, preparer: Arc<dyn AndroidCameraVideoPreparing>) -> Self {
        self.video_preparer = preparer;
        self
    }

    pub(crate) fn inventory(&self) -> Option<&Arc<dyn HostCameraInventory>> {
        self.host_camera_inventory.as_ref()
    }

    pub async fn describe(&self, context: &ToolSessionContext) -> TrailResult<CameraCapabilityDescription> {
        let grounded = self.ground(context).await?;
        let live = matches!(grounded.target, AndroidCameraEmulatorTarget::Live { .. });
        let video = self.video_preparer.available();
        let supported: Vec<CameraSourceKind> =
            [CameraSourceKind::Image, CameraSourceKind::Video, CameraSourceKind::Webcam]
                .into_iter()
                .filter(|kind| video || *kind != CameraSourceKind::Video)
                .collect();
        Ok(CameraCapabilityDescription {
            requires_cold_boot: if live { Vec::new() } else { supported.clone() },
            fit_sources: FIT_SOURCES.into_iter().filter(|kind| supported.contains(kind)).collect(),
            // The Emulator scenes cannot flip what they show: no source takes a mirror.
            mirror_sources: Vec::new(),
            supported_sources: supported,
            // Live, nothing needs a reboot; the wire contract pairs that with `unsupported`.
            cold_boot_policy: if live {
                CameraColdBootPolicy::Unsupported
            } else {
                CameraColdBootPolicy::UserApprovalRequired
            },
            cold_boot_hint: (!live).then(required_flag),
            applies_on: if live { CameraApplyTiming::Immediate } else { CameraApplyTiming::NextCameraOpen },
            surfaces: surfaces(),
            preview_origin: Some(CameraPreviewOrigin::InjectedSource),
            frame: Some(CameraFrameGeometry {
                width: self.storage.canvas.width,
                height: self.storage.canvas.height,
                safe_area: Some(self.storage.canvas.safe_area()),
                source: CameraFrameGeometrySource::PlatformDictated,
            }),
            warnings: grounded.snapshot.diagnostic.iter().cloned().collect(),
            runtime: grounded.snapshot,
        })
    }

    pub async fn set_source(
        &self,
        selection: &CameraSourceSelection,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraMutationPayload> {
        let requested = effective_selection(selection)?;
        let previous = self.ground(context).await?;
        let scene = self.scene(&requested.source, context).await?;
        let recorded = recorded_selection(requested, &scene)?;
        let (registry, device_context, target) = (self.clone(), context.clone(), previous.target);
        // Once the Emulator is asked to switch, the selection that describes it is saved too.
        run_to_completion(async move {
            registry.apply(&scene, &target, &device_context).await?;
            registry.selections.save(
                &AndroidCameraSelectionRecord { scene_mode: scene.scene_mode(), selection: recorded },
                device_context.device_id(),
            )?;
            registry.clean_scene_files(scene.file_path(), device_context.device_id());
            Ok::<_, TrailError>(())
        })
        .await?;
        let current = self.ground(context).await?;
        Ok(mutation(CameraMutationOperation::SetSource, previous.snapshot, current.snapshot))
    }

    pub async fn clear(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let previous = self.ground(context).await?;
        let (registry, device_context, target) = (self.clone(), context.clone(), previous.target);
        run_to_completion(async move {
            registry.apply(&AndroidEmulatorCameraScene::Off, &target, &device_context).await?;
            registry.selections.remove(device_context.device_id())?;
            registry.clean_scene_files(None, device_context.device_id());
            Ok::<_, TrailError>(())
        })
        .await?;
        let current = self.ground(context).await?;
        Ok(mutation(CameraMutationOperation::Clear, previous.snapshot, current.snapshot))
    }

    pub async fn health(&self, context: &ToolSessionContext) -> TrailResult<CameraRuntimeHealthPayload> {
        let runtime = self.ground(context).await?.snapshot;
        Ok(CameraRuntimeHealthPayload { healthy: runtime.state != CameraRuntimeState::Failed, runtime })
    }

    /// Reloads the current scene: a webcam scene reopens the Mac camera.
    pub async fn restart(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let grounded = self.ground(context).await?;
        let AndroidCameraEmulatorTarget::Live { control, .. } = &grounded.target else {
            return Err(cold_boot_required(CameraMutationOperation::RestartRuntime, context));
        };
        control.set_environment(grounded.scene.environment()).await?;
        let current = self.ground(context).await?;
        Ok(mutation(CameraMutationOperation::RestartRuntime, grounded.snapshot, current.snapshot))
    }

    /// The source lives in the Emulator (a webcam is captured only while the guest camera is
    /// open), so Trail holds no producer to stop: release leaves the source as it is.
    pub async fn release(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let grounded = self.ground(context).await?;
        let snapshot = grounded.snapshot;
        Ok(mutation(CameraMutationOperation::ReleaseRuntime, snapshot.clone(), snapshot))
    }

    pub async fn confirm(&self, context: &ToolSessionContext) -> TrailResult<CameraActivationConfirmationPayload> {
        let runtime = self.ground(context).await?.snapshot;
        Ok(CameraActivationConfirmationPayload { confirmed: runtime.state == CameraRuntimeState::Active, runtime })
    }

    pub async fn preview(
        &self,
        request: &CameraPreviewRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload> {
        if request.format != CameraPreviewFormat::Png {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Android Camera preview currently supports PNG output only.",
            )
            .detail("format", request.format.as_str())
            .detail("operation", "preview"));
        }
        let grounded = self.ground(context).await?;
        let shown = grounded.snapshot.active_source.as_ref().or(grounded.snapshot.pending_source.as_ref());
        // An image is the frame Trail composed; a video previews its first frame as the Emulator
        // frame shows it. A webcam has no frame Trail holds: the Mac camera plays in the Emulator.
        let empty = CameraPreviewPayload { frame: None };
        let mut png = match shown.map(|source| source.kind) {
            Some(CameraSourceKind::Image) => match self.storage.read_source(context.device_id())? {
                Some(stored) => stored,
                None => return Ok(empty),
            },
            Some(CameraSourceKind::Video) => {
                let path = match &grounded.scene {
                    AndroidEmulatorCameraScene::Video { path } => Some(path.as_str()),
                    _ => shown.and_then(|source| source.path.as_deref()),
                };
                let Some(path) = path.map(Path::new).filter(|path| is_readable_file(path)) else {
                    return Ok(empty);
                };
                self.video_preparer.poster_png(path, self.storage.canvas).await?
            }
            Some(
                CameraSourceKind::Webcam | CameraSourceKind::Pattern | CameraSourceKind::Blue | CameraSourceKind::Red,
            )
            | None => return Ok(empty),
        };
        let shrink = request
            .max_width
            .filter(|max_width| AndroidCameraPng::dimensions(&png).is_some_and(|(width, _)| *max_width < width));
        let (width, height) = match shrink {
            Some(max_width) => {
                png = AndroidCameraPng::thumbnail(&png, max_width)?;
                AndroidCameraPng::dimensions(&png).ok_or_else(|| {
                    TrailError::new(
                        TrailErrorCode::ProtocolMismatch,
                        "The Android Camera thumbnail encoder returned an invalid PNG.",
                    )
                    .detail("operation", "preview")
                })?
            }
            None => AndroidCameraPng::validated_dimensions(&png)?,
        };
        Ok(CameraPreviewPayload {
            frame: Some(CameraPreviewFrame {
                format: CameraPreviewFormat::Png,
                data: png,
                width,
                height,
                origin: CameraPreviewOrigin::InjectedSource,
                safe_area: self.scaled_safe_area(width, height),
            }),
        })
    }

    /// The Mac cameras the Emulator can use, by AVFoundation unique ID. A live Emulator answers
    /// itself; otherwise the host inventory (the same devices) stands in.
    pub async fn host_cameras(&self, context: &ToolSessionContext) -> TrailResult<Vec<AndroidEmulatorHostCamera>> {
        if let AndroidCameraEmulatorTarget::Live { control, .. } = self.locator.target(context)? {
            return control.host_cameras().await;
        }
        let entries = self.host_camera_inventory.as_ref().map(|inventory| inventory.entries()).unwrap_or_default();
        Ok(entries
            .into_iter()
            .map(|entry| AndroidEmulatorHostCamera { id: entry.unique_id, name: entry.name })
            .collect())
    }

    pub fn source_url(&self, device_id: &DeviceId) -> TrailResult<PathBuf> {
        self.storage.source_url(device_id)
    }

    async fn ground(&self, context: &ToolSessionContext) -> TrailResult<Grounded> {
        let owner = Owner { session_id: context.session_id().to_owned(), generation: context.generation() };
        self.owners().insert(context.device_id().clone(), owner.clone());
        let target = self.locator.target(context)?;
        let record = self.selections.load(context.device_id()).unwrap_or_else(|error| {
            LOG.debug(
                "Android Camera selection record is unreadable; reading the device scene only.",
                &[("error", LogValue::error(&error))],
            );
            None
        });
        let (scene, snapshot) = match &target {
            AndroidCameraEmulatorTarget::Live { control, .. } => {
                let scene = AndroidEmulatorCameraScene::from_environment(&control.environment().await?);
                let shown = snapshot(source_of(&scene, record.as_ref()), None, None);
                (scene, shown)
            }
            AndroidCameraEmulatorTarget::Staged { camera_back, environment_file } => {
                let scene = environment_file.scene().unwrap_or(AndroidEmulatorCameraScene::Off);
                let showing = camera_back.as_deref().and_then(source_of_camera_back);
                let next = source_of(&scene, record.as_ref());
                let state = match (showing, next) {
                    // This boot keeps its own camera until a Trail boot replaces it. With nothing
                    // staged that is a clear waiting for the restart (the daemon and the inspector
                    // read `_clear_requires_cold_boot` as "turns off when the device restarts").
                    (Some(showing), next) => {
                        let code = if next.is_none() {
                            "android_camera_clear_requires_cold_boot"
                        } else {
                            "android_camera_switch_requires_cold_boot"
                        };
                        let pending = next.filter(|next| next.source != showing.source);
                        snapshot(Some(showing), pending, Some(restart_diagnostic(code)))
                    }
                    (None, Some(next)) => {
                        snapshot(None, Some(next), Some(restart_diagnostic("android_camera_cold_boot_required")))
                    }
                    (None, None) => snapshot(None, None, None),
                };
                (scene, state)
            }
        };
        if self.owners().get(context.device_id()) != Some(&owner) {
            return Err(TrailError::new(
                TrailErrorCode::SessionStale,
                "The Android Camera request targets a stale Session generation.",
            )
            .detail("deviceId", context.device_id().as_str()));
        }
        Ok(Grounded { target, scene, snapshot })
    }

    fn owners(&self) -> std::sync::MutexGuard<'_, HashMap<DeviceId, Owner>> {
        self.owners.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn scene(
        &self,
        source: &CameraSource,
        context: &ToolSessionContext,
    ) -> TrailResult<AndroidEmulatorCameraScene> {
        match source.kind {
            CameraSourceKind::Pattern | CameraSourceKind::Blue | CameraSourceKind::Red => {
                Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Unsupported camera source."))
            }
            CameraSourceKind::Image => {
                require_readable_file(source.path.as_deref())?;
                let (storage, source, device_id) = (self.storage.clone(), source.clone(), context.device_id().clone());
                // Decoding and encoding are CPU work, kept off the async workers.
                let path = tokio::task::spawn_blocking(move || storage.prepare_image_scene(&source, &device_id))
                    .await
                    .map_err(|error| {
                        TrailError::new(TrailErrorCode::Internal, "The Android Camera image could not be prepared.")
                            .detail("cause", error.to_string())
                    })??;
                Ok(AndroidEmulatorCameraScene::Image { path })
            }
            CameraSourceKind::Video => {
                require_readable_file(source.path.as_deref())?;
                let path =
                    self.storage.prepare_video_scene(source, context.device_id(), self.video_preparer.as_ref()).await?;
                Ok(AndroidEmulatorCameraScene::Video { path })
            }
            CameraSourceKind::Webcam => {
                let camera = self.resolve_webcam(source.webcam_id.as_deref(), context).await?;
                Ok(AndroidEmulatorCameraScene::Webcam { id: camera.id })
            }
        }
    }

    /// `None` takes the first Mac camera; a `webcam<N>` label takes the Nth.
    async fn resolve_webcam(
        &self,
        requested: Option<&str>,
        context: &ToolSessionContext,
    ) -> TrailResult<AndroidEmulatorHostCamera> {
        let mut cameras = self.host_cameras(context).await?;
        let index = match requested {
            Some(requested) => cameras.iter().position(|camera| camera.id == requested).or_else(|| {
                requested
                    .strip_prefix("webcam")
                    .and_then(|index| index.parse::<usize>().ok())
                    .filter(|index| *index < cameras.len())
            }),
            None => (!cameras.is_empty()).then_some(0),
        };
        index.map(|index| cameras.swap_remove(index)).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Mac camera chosen as the Android Camera source is not connected. Connect it, or choose another \
                 camera or source.",
            )
            .detail("field", "webcamId")
            .detail("reason", "webcam_unavailable")
            .detail("webcamId", requested.unwrap_or("default"))
        })
    }

    /// Live: the Emulator swaps the scene now (it builds the new scene before dropping the old
    /// one, so a failure leaves the camera as it was) and the result is read back. Staged: the
    /// scene waits in `environment.ini` for the next boot Trail starts.
    async fn apply(
        &self,
        scene: &AndroidEmulatorCameraScene,
        target: &AndroidCameraEmulatorTarget,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        match target {
            AndroidCameraEmulatorTarget::Live { control, .. } => {
                control.set_environment(scene.environment()).await?;
                let shown = AndroidEmulatorCameraScene::from_environment(&control.environment().await?);
                if shown == *scene {
                    return Ok(());
                }
                Err(TrailError::new(
                    TrailErrorCode::ProtocolMismatch,
                    "The Android Emulator did not switch its camera to the requested source.",
                )
                .retryable(true)
                .detail("deviceId", context.device_id().as_str())
                .detail("requested", scene.scene_mode())
                .detail("shown", shown.scene_mode()))
            }
            AndroidCameraEmulatorTarget::Staged { environment_file, .. } => environment_file.write(scene),
        }
    }

    fn clean_scene_files(&self, keeping: Option<&str>, device_id: &DeviceId) {
        if let Err(error) =
            self.storage.remove_scene_files(keeping, device_id, AndroidCameraStorage::RECENT_VIDEOS_KEPT)
        {
            LOG.debug("Android Camera could not remove an old scene image.", &[("error", LogValue::error(&error))]);
        }
    }

    fn scaled_safe_area(&self, width: i64, height: i64) -> CameraFrameRect {
        let canvas = self.storage.canvas;
        let canonical = canvas.safe_area();
        let x = canonical.x * width / canvas.width;
        let y = canonical.y * height / canvas.height;
        let scaled_width = (canonical.width as f64 * width as f64 / canvas.width as f64).round() as i64;
        let scaled_height = (canonical.height as f64 * height as f64 / canvas.height as f64).round() as i64;
        CameraFrameRect {
            x,
            y,
            width: (width - x).min(scaled_width.max(1)),
            height: (height - y).min(scaled_height.max(1)),
        }
    }
}

/// The source a scene shows. Trail's saved selection describes it when it produced this exact
/// scene; any other scene is reported as what it is.
fn source_of(
    scene: &AndroidEmulatorCameraScene,
    record: Option<&AndroidCameraSelectionRecord>,
) -> Option<ResolvedSource> {
    if let Some(record) = record.filter(|record| record.scene_mode == scene.scene_mode()) {
        // A record without `mirror` decodes a webcam as mirrored; the Emulator never mirrors, so
        // report what it shows.
        let effective = effective_selection(&record.selection).unwrap_or_else(|error| {
            LOG.debug("Android Camera saved selection is reported as saved", &[("error", LogValue::error(&error))]);
            record.selection.clone()
        });
        return Some(ResolvedSource { source: effective.source, application_id: Some(effective.application_id) });
    }
    match scene {
        AndroidEmulatorCameraScene::Off | AndroidEmulatorCameraScene::Other { .. } => None,
        AndroidEmulatorCameraScene::Image { path } => {
            resolved(CameraSourceKind::Image, Some(path), None, CameraSourceFit::Contain)
        }
        AndroidEmulatorCameraScene::Video { path } => {
            resolved(CameraSourceKind::Video, Some(path), None, CameraSourceFit::Contain)
        }
        AndroidEmulatorCameraScene::Webcam { id } => {
            resolved(CameraSourceKind::Webcam, None, Some(id), CameraSourceFit::Cover)
        }
    }
}

/// What a non-Trail boot's `-camera-back` shows.
fn source_of_camera_back(value: &str) -> Option<ResolvedSource> {
    if let Some(path) = value.strip_prefix("imagefile:") {
        resolved(CameraSourceKind::Image, Some(path), None, CameraSourceFit::Contain)
    } else if let Some(path) = value.strip_prefix("videofile:") {
        resolved(CameraSourceKind::Video, Some(path), None, CameraSourceFit::Contain)
    } else if value.starts_with("webcam") {
        resolved(CameraSourceKind::Webcam, None, Some(value), CameraSourceFit::Cover)
    } else {
        None
    }
}

/// An unmirrored source the device shows; `None` when its path or ID is not a valid source.
fn resolved(
    kind: CameraSourceKind,
    path: Option<&str>,
    webcam_id: Option<&str>,
    fit: CameraSourceFit,
) -> Option<ResolvedSource> {
    match CameraSource::new(kind, path.map(str::to_owned), webcam_id.map(str::to_owned), fit, Some(false)) {
        Ok(source) => Some(ResolvedSource { source, application_id: None }),
        Err(error) => {
            LOG.debug("The Android Camera scene names no valid source", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

fn snapshot(
    active: Option<ResolvedSource>,
    pending: Option<ResolvedSource>,
    diagnostic: Option<SafeDiagnostic>,
) -> CameraRuntimeSnapshot {
    let state = if active.is_some() {
        CameraRuntimeState::Active
    } else if pending.is_some() {
        CameraRuntimeState::Pending
    } else {
        CameraRuntimeState::Off
    };
    let application_id = active
        .as_ref()
        .and_then(|source| source.application_id.clone())
        .or_else(|| pending.as_ref().and_then(|source| source.application_id.clone()));
    let mut snapshot = CameraRuntimeSnapshot::new(state);
    snapshot.active_source = active.map(|resolved| resolved.source);
    snapshot.pending_source = pending.map(|resolved| resolved.source);
    snapshot.application_id = application_id;
    snapshot.diagnostic = diagnostic;
    snapshot
}

/// The selection as the Emulator applies it. A webcam scene has no fit: the Emulator crops the Mac
/// camera to fill its frame, so a webcam reads `cover`. Nothing on the Emulator mirrors, so a
/// requested mirror reads `false` instead of being silently dropped.
fn effective_selection(selection: &CameraSourceSelection) -> TrailResult<CameraSourceSelection> {
    let source = &selection.source;
    let webcam_needs_cover = source.kind == CameraSourceKind::Webcam && source.fit != CameraSourceFit::Cover;
    if !webcam_needs_cover && !source.mirror {
        return Ok(selection.clone());
    }
    CameraSourceSelection::new(
        CameraSource::new(
            source.kind,
            source.path.clone(),
            source.webcam_id.clone(),
            if webcam_needs_cover { CameraSourceFit::Cover } else { source.fit },
            Some(false),
        )?,
        selection.application_id.clone(),
    )
}

/// A webcam is recorded by the Mac camera the scene opened (its AVFoundation unique ID), not by the
/// default or `webcamN` label it was asked by: what runs names the camera.
fn recorded_selection(
    selection: CameraSourceSelection,
    scene: &AndroidEmulatorCameraScene,
) -> TrailResult<CameraSourceSelection> {
    let AndroidEmulatorCameraScene::Webcam { id } = scene else { return Ok(selection) };
    if selection.source.webcam_id.as_ref() == Some(id) {
        return Ok(selection);
    }
    CameraSourceSelection::new(
        CameraSource::new(CameraSourceKind::Webcam, None, Some(id.clone()), selection.source.fit, Some(false))?,
        selection.application_id,
    )
}

fn mutation(
    operation: CameraMutationOperation,
    previous: CameraRuntimeSnapshot,
    current: CameraRuntimeSnapshot,
) -> CameraMutationPayload {
    let disposition = if previous == current {
        CameraTransactionDisposition::Unchanged
    } else {
        CameraTransactionDisposition::Committed
    };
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

fn is_readable_file(path: &Path) -> bool {
    path.is_file() && std::fs::File::open(path).is_ok()
}

fn require_readable_file(path: Option<&str>) -> TrailResult<()> {
    let Some(path) = path else {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The Android Camera source is incomplete.")
            .detail("field", "path"));
    };
    if is_readable_file(Path::new(path)) {
        return Ok(());
    }
    Err(TrailError::new(TrailErrorCode::InvalidArgument, "The Android Camera source file is unavailable.")
        .detail("field", "path")
        .detail("reason", "source_file_unavailable"))
}

fn restart_diagnostic(code: &str) -> SafeDiagnostic {
    SafeDiagnostic::new(
        code,
        "This Emulator was not started by Trail, so its camera switches after the device restarts from Trail.",
        vec![DiagnosticField::new("requiredFlag", required_flag())],
    )
}

fn cold_boot_required(operation: CameraMutationOperation, context: &ToolSessionContext) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "This Android Emulator was not started by Trail; restart the device from Trail to switch its camera live.",
    )
    .retryable(true)
    .detail("operation", operation.as_str())
    .detail("reason", "cold_boot_required")
    .detail("deviceId", context.device_id().as_str())
    .detail("requiredFlag", required_flag())
}

fn surfaces() -> Vec<CameraSurfaceCoverage> {
    let surface = |id: &str, supported: bool, note: Option<&str>| CameraSurfaceCoverage {
        id: id.to_owned(),
        supported,
        note: note.map(str::to_owned),
    };
    vec![
        surface("preview", true, None),
        surface("photo", true, None),
        surface("frames", true, None),
        surface("metadata", true, Some("Barcode libraries in the guest app receive the injected frames.")),
        surface("picker", true, Some("ACTION_IMAGE_CAPTURE uses the same injected Emulator Camera device.")),
        surface("mirroring", false, Some("The Emulator Camera backend does not expose a Trail mirroring control.")),
        surface(
            "backgroundRemoval",
            false,
            Some("Host background removal is not part of the Emulator Camera backend."),
        ),
        surface(
            "systemFrames",
            false,
            Some("System Camera UI frames are outside the Emulator Camera injection surface."),
        ),
    ]
}

/// The selection that produced a scene: the scene keeps only the composed image, so the original
/// path, fit and app are saved beside it, keyed by the exact `scene.mode` they produced.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AndroidCameraSelectionRecord {
    #[serde(rename = "sceneMode")]
    pub scene_mode: String,
    pub selection: CameraSourceSelection,
}

#[derive(Serialize, Deserialize)]
struct Envelope {
    version: u32,
    #[serde(rename = "deviceID")]
    device_id: String,
    record: AndroidCameraSelectionRecord,
}

const SELECTION_VERSION: u32 = 2;

#[derive(Debug, Clone)]
pub struct AndroidCameraSelectionStore {
    root: PathBuf,
}

impl AndroidCameraSelectionStore {
    pub fn new(data_directory: &Path) -> Self {
        Self { root: TrailPaths::new(standardized(data_directory)).runtime().join("android-camera") }
    }

    /// `None` when absent. A record of another version is a protocol mismatch.
    pub fn load(&self, device_id: &DeviceId) -> TrailResult<Option<AndroidCameraSelectionRecord>> {
        let mismatch = || {
            TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android Camera selection record is from another Trail version.",
            )
            .detail("deviceId", device_id.as_str())
        };
        let data = match std::fs::read(self.url(device_id)) {
            Ok(data) => data,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(mismatch().detail("cause", error.to_string())),
        };
        let envelope: Envelope =
            serde_json::from_slice(&data).map_err(|error| mismatch().detail("cause", error.to_string()))?;
        if envelope.version != SELECTION_VERSION || envelope.device_id != device_id.as_str() {
            return Err(mismatch());
        }
        Ok(Some(envelope.record))
    }

    pub fn save(&self, record: &AndroidCameraSelectionRecord, device_id: &DeviceId) -> TrailResult<()> {
        let failed = |cause: String| selection_error("saved", device_id, cause);
        let envelope =
            Envelope { version: SELECTION_VERSION, device_id: device_id.as_str().to_owned(), record: record.clone() };
        let data = serde_json::to_vec(&envelope).map_err(|error| failed(error.to_string()))?;
        std::fs::create_dir_all(&self.root)
            .and_then(|()| write_atomically(&self.url(device_id), &data))
            .map_err(|error| failed(error.to_string()))
    }

    pub fn remove(&self, device_id: &DeviceId) -> TrailResult<()> {
        match std::fs::remove_file(self.url(device_id)) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                Err(selection_error("removed", device_id, error.to_string()))
            }
            _ => Ok(()),
        }
    }

    fn url(&self, device_id: &DeviceId) -> PathBuf {
        self.root.join(format!("{}.json", stable_key(device_id.as_str().as_bytes())))
    }
}

fn selection_error(action: &str, device_id: &DeviceId, cause: String) -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        format!("The Android Camera selection could not be {action}."),
    )
    .retryable(true)
    .detail("deviceId", device_id.as_str())
    .detail("cause", cause)
}
