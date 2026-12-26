use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{
    Buffering, DeviceNamespace, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_device::SafeDiagnostic;
use trail_ios_toolchain::IosSimulatorConfiguration;
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    CameraActivationConfirmationPayload, CameraApplyTiming, CameraCapabilityDescription, CameraCodesPayload,
    CameraColdBootPolicy, CameraFrameGeometry, CameraFrameGeometrySource, CameraFrameRect, CameraHealthChangeObserving,
    CameraMutationPayload, CameraPreviewOrigin, CameraPreviewPayload, CameraPreviewRequest, CameraRuntimeHealthPayload,
    CameraRuntimeSnapshot, CameraSourceKind, CameraSourceSelection, CameraSurfaceCoverage, CameraToolProvider,
    HostCameraCatalog, HostCameraDevice, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus,
    ToolOperationAvailability, ToolProvider, ToolSessionContext,
};

use crate::IOS_SIMULATOR_TOOLS_PROVIDER_ID;
use crate::camera_diagnostics::{camera_unavailable_diagnostic, webcam_diagnostic};
use crate::camera_host_catalog::{CameraHostAuthorization, CameraHostCatalog, CameraHostDevice};
use crate::camera_registry::{IosSimulatorCameraProviderRegistry, IosSimulatorCameraRuntimeFactory, camera_geometry};
use crate::camera_runtime::IosSimulatorCameraRuntime;
use crate::camera_selection_store::IosSimulatorCameraSelectionStore;
use crate::hooks_coordinator::IosSimulatorHooksCoordinator;

static HEALTH_LOG: Logger = Logger::new(Area::Ios, "camera-health");

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct IosHostCameraCatalogSnapshot {
    pub authorization: CameraHostAuthorization,
    pub devices: Vec<CameraHostDevice>,
    pub default_device_id: Option<String>,
}

#[async_trait]
pub(crate) trait IosHostCameraCatalogListing: Send + Sync {
    async fn snapshot(&self) -> TrailResult<IosHostCameraCatalogSnapshot>;
}

struct SystemIosHostCameraCatalog;

#[async_trait]
impl IosHostCameraCatalogListing for SystemIosHostCameraCatalog {
    /// Cameras are listed only with the grant: discovery never asks for it.
    async fn snapshot(&self) -> TrailResult<IosHostCameraCatalogSnapshot> {
        let authorization = CameraHostCatalog::authorization();
        let authorized = authorization == CameraHostAuthorization::Authorized;
        Ok(IosHostCameraCatalogSnapshot {
            authorization,
            devices: if authorized { CameraHostCatalog::devices() } else { Vec::new() },
            default_device_id: authorized.then(CameraHostCatalog::default_device_id).flatten(),
        })
    }
}

/// The camera capability of the iOS Simulator tools.
pub fn ios_simulator_camera_capability(hooks_ready: bool) -> ToolCapabilityAvailability {
    let status = if hooks_ready { ToolCapabilityStatus::Ready } else { ToolCapabilityStatus::Degraded };
    let operations =
        ["clear", "codes", "confirm", "describe", "health", "host-cameras", "preview", "release", "restart", "set"]
            .into_iter()
            .map(|operation| {
                // Listing the Mac's cameras needs no hooks.
                let ready = hooks_ready || operation == "host-cameras";
                let status = if ready { ToolCapabilityStatus::Ready } else { ToolCapabilityStatus::Unavailable };
                let diagnostic = (!ready).then(|| camera_unavailable_diagnostic(Some(operation)));
                ToolOperationAvailability::new(operation, status, diagnostic)
            })
            .collect();
    let diagnostic = (!hooks_ready).then(|| camera_unavailable_diagnostic(None));
    ToolCapabilityAvailability::new(ToolCapabilityId::Camera, status, operations, diagnostic)
}

/// The simulated camera of an iOS Simulator app, fed from the Mac.
#[derive(Clone)]
pub struct IosSimulatorCameraTool {
    configuration: IosSimulatorConfiguration,
    hooks: IosSimulatorHooksCoordinator,
    registry: IosSimulatorCameraProviderRegistry,
}

impl IosSimulatorCameraTool {
    /// The chosen source of each device is saved under the data directory.
    pub fn new(configuration: IosSimulatorConfiguration, hooks: IosSimulatorHooksCoordinator) -> Self {
        Self::with_runtime_factory(configuration, hooks, Arc::new(|_| IosSimulatorCameraRuntime::default()))
    }

    pub fn with_runtime_factory(
        configuration: IosSimulatorConfiguration,
        hooks: IosSimulatorHooksCoordinator,
        factory: IosSimulatorCameraRuntimeFactory,
    ) -> Self {
        let selections = IosSimulatorCameraSelectionStore::new(configuration.clone());
        let registry = IosSimulatorCameraProviderRegistry::new(factory, Some(selections));
        Self { configuration, hooks, registry }
    }

    fn require_context(context: &ToolSessionContext) -> TrailResult<()> {
        if context.device_id().namespace() == DeviceNamespace::IosSimulator {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Camera hooks require an iOS Simulator Session.")
            .detail("deviceId", context.device_id().as_str()))
    }

    async fn runtime_snapshot(&self, context: &ToolSessionContext) -> TrailResult<CameraRuntimeSnapshot> {
        self.registry.snapshot(context, &self.configuration, &self.hooks).await
    }

    pub(crate) async fn list_host_cameras_from(
        &self,
        context: &ToolSessionContext,
        catalog: &dyn IosHostCameraCatalogListing,
    ) -> TrailResult<HostCameraCatalog> {
        Self::require_context(context)?;
        let runtime = self.runtime_snapshot(context).await?;
        host_camera_catalog(catalog.snapshot().await?, &runtime)
    }
}

pub(crate) fn host_camera_catalog(
    snapshot: IosHostCameraCatalogSnapshot,
    runtime: &CameraRuntimeSnapshot,
) -> TrailResult<HostCameraCatalog> {
    let authorized = snapshot.authorization == CameraHostAuthorization::Authorized;
    let authorization_diagnostic = (!authorized).then(|| webcam_diagnostic(snapshot.authorization));
    let selected_source = runtime.active_source.as_ref().or(runtime.pending_source.as_ref());
    let default = snapshot.default_device_id.as_ref();
    let devices = snapshot
        .devices
        .iter()
        .map(|device| {
            let selected = match selected_source.filter(|source| source.kind == CameraSourceKind::Webcam) {
                None => Some(false),
                Some(source) => source.webcam_id.as_ref().or(default).map(|id| *id == device.id),
            };
            HostCameraDevice::new(
                device.id.clone(),
                device.name.clone(),
                device.kind.tool_value(),
                authorized,
                selected,
                default.map(|id| *id == device.id),
                authorization_diagnostic.iter().cloned().collect(),
            )
        })
        .collect::<TrailResult<Vec<_>>>()?;
    let diagnostics = match authorization_diagnostic {
        Some(diagnostic) => vec![diagnostic],
        None if devices.is_empty() => vec![webcam_diagnostic(CameraHostAuthorization::Authorized)],
        None => Vec::new(),
    };
    HostCameraCatalog::new(snapshot.authorization.tool_value(), devices, diagnostics)
}

fn camera_surfaces() -> Vec<CameraSurfaceCoverage> {
    [
        ("preview", true, None),
        ("photo", true, None),
        ("frames", true, Some("BGRA frames are delivered to the capture delegate at the producer frame rate.")),
        ("metadata", true, Some("The injected metadata reader supports QR codes through CoreImage.")),
        ("picker", false, Some("UIImagePickerController is outside the current Camera surface.")),
        ("movieFile", false, Some("AVCaptureMovieFileOutput recording is outside the current Camera surface.")),
        ("mirroring", false, Some("Trail preserves source pixels and does not opt into host Camera mirroring.")),
        ("backgroundRemoval", false, Some("AVFoundation background replacement and removal effects are not applied.")),
        ("systemFrames", false, Some("System Camera UI frames are outside the injected AVFoundation surface.")),
    ]
    .into_iter()
    .map(|(id, supported, note)| CameraSurfaceCoverage { id: id.to_owned(), supported, note: note.map(str::to_owned) })
    .collect()
}

#[async_trait]
impl ToolProvider for IosSimulatorCameraTool {
    fn provider_id(&self) -> &str {
        IOS_SIMULATOR_TOOLS_PROVIDER_ID
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn capabilities(&self, _context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        Ok(vec![ios_simulator_camera_capability(self.hooks.hook_binary_is_available().await)])
    }
}

impl trail_base::Capabilities for IosSimulatorCameraTool {
    fn offer_capabilities(self: Arc<Self>, request: &mut trail_base::CapabilityRequest) {
        request.offer::<dyn CameraToolProvider>(|| self.clone());
        request.offer::<dyn CameraHealthChangeObserving>(|| self.clone());
    }
}

#[async_trait]
impl CameraToolProvider for IosSimulatorCameraTool {
    async fn list_host_cameras(&self, context: &ToolSessionContext) -> TrailResult<HostCameraCatalog> {
        self.list_host_cameras_from(context, &SystemIosHostCameraCatalog).await
    }

    async fn describe_camera(&self, context: &ToolSessionContext) -> TrailResult<CameraCapabilityDescription> {
        Self::require_context(context)?;
        let runtime = self.runtime_snapshot(context).await?;
        let hook_available = self.hooks.hook_binary_is_available().await;
        let host_catalog = host_camera_catalog(SystemIosHostCameraCatalog.snapshot().await?, &runtime)?;
        let geometry = camera_geometry(context).await?;

        // Webcam is always listed: choosing it is where the person sees the Mac's grant (not asked
        // yet, denied, restricted) or a missing camera and the action that fixes it. Whether it can
        // run is the host catalog's answer, not the menu's.
        let supported = vec![CameraSourceKind::Image, CameraSourceKind::Video, CameraSourceKind::Webcam];
        let mut warnings: Vec<SafeDiagnostic> = host_catalog.diagnostics.clone();
        if !hook_available {
            warnings.push(camera_unavailable_diagnostic(None));
        }

        let mut description = CameraCapabilityDescription::new(supported, runtime);
        description.requires_cold_boot = Vec::new();
        description.cold_boot_policy = CameraColdBootPolicy::Unsupported;
        description.applies_on = CameraApplyTiming::Immediate;
        description.surfaces = camera_surfaces();
        description.preview_origin = Some(CameraPreviewOrigin::InjectedSource);
        description.frame = Some(CameraFrameGeometry {
            width: geometry.width,
            height: geometry.height,
            safe_area: Some(CameraFrameRect {
                x: geometry.safe_area.x,
                y: geometry.safe_area.y,
                width: geometry.safe_area.width,
                height: geometry.safe_area.height,
            }),
            source: CameraFrameGeometrySource::TrailCanonical,
        });
        description.warnings = warnings;
        Ok(description)
    }

    async fn set_camera_source(
        &self,
        selection: &CameraSourceSelection,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraMutationPayload> {
        Self::require_context(context)?;
        self.registry.set_source(selection, context, &self.configuration, &self.hooks).await
    }

    async fn clear_camera(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Self::require_context(context)?;
        self.registry.clear(context, &self.configuration, &self.hooks, false).await
    }

    async fn clear_camera_keeping_selection(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Self::require_context(context)?;
        self.registry.clear(context, &self.configuration, &self.hooks, true).await
    }

    async fn camera_runtime_health(&self, context: &ToolSessionContext) -> TrailResult<CameraRuntimeHealthPayload> {
        Self::require_context(context)?;
        self.registry.health(context, &self.configuration, &self.hooks).await
    }

    async fn restart_camera_runtime(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Self::require_context(context)?;
        self.registry.restart(context).await
    }

    async fn release_camera_runtime(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Self::require_context(context)?;
        self.registry.release(context).await
    }

    async fn confirm_camera_active(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraActivationConfirmationPayload> {
        Self::require_context(context)?;
        self.registry.confirm(context, &self.configuration, &self.hooks).await
    }

    async fn camera_preview(
        &self,
        request: &CameraPreviewRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload> {
        Self::require_context(context)?;
        self.registry.preview(*request, context).await
    }

    async fn read_camera_codes(&self, context: &ToolSessionContext) -> TrailResult<CameraCodesPayload> {
        Self::require_context(context)?;
        self.registry.read_codes(context).await
    }
}

#[async_trait]
impl CameraHealthChangeObserving for IosSimulatorCameraTool {
    /// Each element is a health read without the guest hook probe: it never touches the device,
    /// and waits only for a Camera transaction already running.
    async fn camera_health_changes(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<EventStream<CameraRuntimeHealthPayload>> {
        Self::require_context(context)?;
        let (registry, hooks) = (self.registry.clone(), self.hooks.clone());
        let device_id = context.device_id().clone();
        let mut signals = registry.producer_health_signals(&device_id);
        let (sender, payloads) = event_stream(Buffering::Newest(1));
        let events = sender.clone();
        let relay = OwnedTask::spawn(async move {
            while signals.next().await.is_some() {
                match registry.producer_health(&device_id, Some(&hooks)).await {
                    Ok(payload) => {
                        events.send(payload);
                    }
                    // The next signal reads again; one failed read must not end the observation.
                    Err(error) => HEALTH_LOG.debug(
                        "Camera producer health read failed",
                        &[("device", LogValue::id(device_id.as_str())), ("cause", LogValue::error(&error))],
                    ),
                }
            }
            events.finish();
        });
        sender.on_termination(move |_| drop(relay));
        Ok(payloads)
    }
}

#[cfg(test)]
#[path = "tests/camera_tool.rs"]
mod tests;
