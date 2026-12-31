//! The Emulator's Camera tool: the registry's answers, fenced to the running instance, plus the
//! host's camera grant a webcam source needs.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_android::AndroidRunningInstance;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    CameraActivationConfirmationPayload, CameraCapabilityDescription, CameraCodesPayload, CameraMutationPayload,
    CameraPreviewFormat, CameraPreviewPayload, CameraPreviewRequest, CameraRuntimeHealthPayload, CameraRuntimeSnapshot,
    CameraSourceKind, CameraSourceSelection, CameraToolProvider, HostCameraAuthorizationState, HostCameraCatalog,
    HostCameraDevice, HostCameraInventory, HostCameraKind, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use super::AndroidCameraVideoPreparing;
use crate::emulator::AndroidEmulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Android, "camera");

/// How long a webcam choice waits for an undecided macOS camera prompt before answering.
const PROMPT_GRACE: Duration = Duration::from_secs(3);

const OPERATIONS: [&str; 10] =
    ["clear", "codes", "confirm", "describe", "health", "host-cameras", "preview", "release", "restart", "set"];

#[async_trait]
impl CameraToolProvider for AndroidEmulatorToolsProvider {
    async fn list_host_cameras(&self, context: &ToolSessionContext) -> TrailResult<HostCameraCatalog> {
        let instance = self.require_camera_context(context).await?;
        let registry = &self.platform.camera_registry;
        let description = registry.describe(context).await?;
        let cameras = registry.host_cameras(context).await?;
        self.confirm_instance(&instance, context).await?;

        let selected_source = description.runtime.active_source.or(description.runtime.pending_source);
        let inventory = registry.inventory().map(|inventory| inventory.entries()).unwrap_or_default();
        let devices = cameras
            .into_iter()
            .enumerate()
            .map(|(index, camera)| {
                let selected = match &selected_source {
                    Some(source) if source.kind == CameraSourceKind::Webcam => {
                        source.webcam_id.as_ref().map(|selected| *selected == camera.id)
                    }
                    _ => Some(false),
                };
                // The Emulator names a camera; the host inventory knows what it is.
                let kind = inventory
                    .iter()
                    .find(|entry| entry.unique_id == camera.id)
                    .map_or(HostCameraKind::Unknown, |entry| entry.kind);
                HostCameraDevice::new(camera.id, camera.name, kind, true, selected, Some(index == 0), Vec::new())
            })
            .collect::<TrailResult<Vec<_>>>()?;
        let authorization = registry
            .inventory()
            .map_or(HostCameraAuthorizationState::NotApplicable, |inventory| inventory.authorization());
        HostCameraCatalog::new(authorization, devices, Vec::new())
    }

    async fn describe_camera(&self, context: &ToolSessionContext) -> TrailResult<CameraCapabilityDescription> {
        let instance = self.require_camera_context(context).await?;
        let mut description = self.platform.camera_registry.describe(context).await?;
        self.confirm_instance(&instance, context).await?;
        if let Some(diagnostic) = self.host_camera_grant_diagnostic(&description.runtime) {
            description.warnings.push(diagnostic);
        }
        Ok(description)
    }

    async fn set_camera_source(
        &self,
        selection: &CameraSourceSelection,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraMutationPayload> {
        let instance = self.require_camera_context(context).await?;
        if selection.source.kind == CameraSourceKind::Webcam {
            self.require_host_camera_grant(context).await?;
        }
        let mutation = self.platform.camera_registry.set_source(selection, context).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(mutation)
    }

    async fn clear_camera(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let instance = self.require_camera_context(context).await?;
        let mutation = self.platform.camera_registry.clear(context).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(mutation)
    }

    async fn camera_runtime_health(&self, context: &ToolSessionContext) -> TrailResult<CameraRuntimeHealthPayload> {
        let instance = self.require_camera_context(context).await?;
        let mut health = self.platform.camera_registry.health(context).await?;
        self.confirm_instance(&instance, context).await?;
        // A webcam without Trail's grant boots and opens, yet the guest never gets a frame.
        if self.host_camera_grant_diagnostic(&health.runtime).is_some() {
            health.healthy = false;
        }
        Ok(health)
    }

    async fn restart_camera_runtime(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let instance = self.require_camera_context(context).await?;
        let mutation = self.platform.camera_registry.restart(context).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(mutation)
    }

    async fn release_camera_runtime(&self, context: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        let instance = self.require_camera_context(context).await?;
        let mutation = self.platform.camera_registry.release(context).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(mutation)
    }

    async fn confirm_camera_active(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraActivationConfirmationPayload> {
        let instance = self.require_camera_context(context).await?;
        let confirmation = self.platform.camera_registry.confirm(context).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(confirmation)
    }

    async fn camera_preview(
        &self,
        request: &CameraPreviewRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload> {
        let instance = self.require_camera_context(context).await?;
        let preview = self.platform.camera_registry.preview(request, context).await?;
        self.confirm_instance(&instance, context).await?;
        Ok(preview)
    }

    async fn read_camera_codes(&self, context: &ToolSessionContext) -> TrailResult<CameraCodesPayload> {
        self.require_camera_context(context).await?;
        Err(self.camera_unavailable("codes", "host_decoder_unavailable"))
    }
}

impl AndroidEmulatorToolsProvider {
    /// Gives the camera what only the host has: its camera grant and inventory, and the composer of
    /// video sources. Called while composing, before the provider is shared.
    pub fn with_camera_host(
        mut self,
        inventory: Option<Arc<dyn HostCameraInventory>>,
        video_preparer: Arc<dyn AndroidCameraVideoPreparing>,
    ) -> TrailResult<Self> {
        let platform = Arc::get_mut(&mut self.platform).ok_or_else(|| {
            TrailError::new(TrailErrorCode::Internal, "The Android Camera host was set on a provider already in use.")
        })?;
        platform.camera_registry =
            platform.camera_registry.clone().host_camera_inventory(inventory).video_preparer(video_preparer);
        Ok(self)
    }

    pub(crate) fn camera_capability(&self) -> ToolCapabilityAvailability {
        if let Some(host) = &self.host_tool_diagnostic() {
            let operations = OPERATIONS
                .iter()
                .map(|operation| {
                    ToolOperationAvailability::new(
                        *operation,
                        ToolCapabilityStatus::Unavailable,
                        Some(self.camera_unavailable_diagnostic(Some(operation), Some(host))),
                    )
                })
                .collect();
            return ToolCapabilityAvailability::new(
                ToolCapabilityId::Camera,
                ToolCapabilityStatus::Unavailable,
                operations,
                Some(self.camera_unavailable_diagnostic(None, Some(host))),
            );
        }

        let operations = OPERATIONS
            .iter()
            .map(|operation| {
                let provider = DiagnosticField::new("providerId", self.id());
                let degraded = |code: &str, message: &str, fields: Vec<DiagnosticField>| {
                    ToolOperationAvailability::new(
                        *operation,
                        ToolCapabilityStatus::Degraded,
                        Some(SafeDiagnostic::new(code, message, fields)),
                    )
                };
                match *operation {
                    "clear" => degraded(
                        "android_camera_clear_cold_boot_conditional",
                        "Clear applies immediately when Trail started the Emulator; otherwise on its next Trail boot.",
                        vec![provider],
                    ),
                    "set" => degraded(
                        "android_camera_set_cold_boot_conditional",
                        "Every source applies immediately when Trail started the Emulator; otherwise on its next \
                         Trail boot.",
                        vec![provider],
                    ),
                    "preview" => degraded(
                        "android_camera_preview_format_limited",
                        "Android Camera preview supports PNG output only.",
                        vec![provider, DiagnosticField::new("supportedFormat", CameraPreviewFormat::Png.as_str())],
                    ),
                    "confirm" => degraded(
                        "android_camera_confirmation_boot_mode_only",
                        "Android Camera confirmation verifies boot mode and source selection only.",
                        vec![provider],
                    ),
                    "health" => degraded(
                        "android_camera_health_state_only",
                        "Android Camera health reports the source state machine without a host producer.",
                        vec![provider],
                    ),
                    "restart" => degraded(
                        "android_camera_restart_reloads_scene",
                        "Android Camera restart reloads the Emulator scene; an Emulator Trail did not start needs the \
                         user-approved device restart.",
                        vec![provider],
                    ),
                    "codes" => ToolOperationAvailability::new(
                        *operation,
                        ToolCapabilityStatus::Unavailable,
                        Some(self.camera_unavailable_diagnostic(Some(operation), None)),
                    ),
                    _ => ToolOperationAvailability::new(*operation, ToolCapabilityStatus::Ready, None),
                }
            })
            .collect();
        ToolCapabilityAvailability::new(
            ToolCapabilityId::Camera,
            ToolCapabilityStatus::Degraded,
            operations,
            Some(SafeDiagnostic::new(
                "android_camera_partially_available",
                "Android Camera injection is available without host code decoding or implicit Emulator reboot.",
                vec![DiagnosticField::new("providerId", self.id())],
            )),
        )
    }

    async fn require_camera_context(&self, context: &ToolSessionContext) -> TrailResult<AndroidRunningInstance> {
        self.validate(context)?;
        if self.adb_executable_path().is_none() {
            return Err(self.camera_unavailable("camera", "host_tools_unavailable"));
        }
        context.access.ping().await?;
        self.require_instance(context).await
    }

    fn camera_unavailable(&self, operation: &str, reason: &str) -> TrailError {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Android Camera operation is unavailable.")
            .detail("providerId", self.id())
            .detail("operation", operation)
            .detail("reason", reason)
    }

    fn camera_unavailable_diagnostic(
        &self,
        operation: Option<&str>,
        fallback: Option<&SafeDiagnostic>,
    ) -> SafeDiagnostic {
        let mut fields = vec![
            DiagnosticField::new("providerId", self.id()),
            DiagnosticField::new("capability", ToolCapabilityId::Camera.as_str()),
        ];
        if let Some(operation) = operation {
            fields.push(DiagnosticField::new("operation", operation));
        }
        if let Some(fallback) = fallback {
            fields.push(DiagnosticField::new("cause", fallback.code.clone()));
        }
        let reason = match operation {
            Some("codes") => "host_decoder_unavailable".to_owned(),
            _ => fallback.map_or_else(|| "operation_unavailable".to_owned(), |fallback| fallback.code.clone()),
        };
        fields.push(DiagnosticField::new("reason", reason));
        SafeDiagnostic::new(
            "android_camera_operation_unavailable",
            "The Android Camera operation is unavailable.",
            fields,
        )
    }

    /// Why a webcam source shows no frame: the Emulator opens the Mac camera as a child of Trail,
    /// and without Trail's grant the guest camera stays black while every state reads active.
    fn host_camera_grant_diagnostic(&self, runtime: &CameraRuntimeSnapshot) -> Option<SafeDiagnostic> {
        let source = runtime.active_source.as_ref().or(runtime.pending_source.as_ref());
        if source?.kind != CameraSourceKind::Webcam {
            return None;
        }
        let state = self.platform.camera_registry.inventory()?.authorization();
        let reason = match state {
            HostCameraAuthorizationState::Authorized | HostCameraAuthorizationState::NotApplicable => return None,
            HostCameraAuthorizationState::NotDetermined => "not_determined",
            HostCameraAuthorizationState::Denied | HostCameraAuthorizationState::Restricted => state.as_str(),
        };
        Some(SafeDiagnostic::new(
            format!("android_camera_host_authorization_{reason}"),
            format!(
                "Trail has no access to the Mac camera ({}), so the webcam sends no frame. Allow it in System \
                 Settings, Privacy & Security, Camera.",
                state.as_str()
            ),
            vec![
                DiagnosticField::new("capability", ToolCapabilityId::Camera.as_str()),
                DiagnosticField::new("source", CameraSourceKind::Webcam.as_str()),
                DiagnosticField::new("authorization", state.as_str()),
            ],
        ))
    }

    /// The Emulator captures the Mac camera as a child of Trail, so a webcam source needs Trail's
    /// camera grant. The prompt appears while the source is chosen, never during discovery, and a
    /// refused grant fails here instead of switching the Emulator to a black camera.
    ///
    /// The macOS prompt waits for the user for as long as it takes, and the Camera mutation holds
    /// the device meanwhile. So an undecided grant is asked for in the background and this call
    /// answers at once; the user chooses the webcam again after answering. A grant decided within
    /// the grace goes straight on.
    async fn require_host_camera_grant(&self, context: &ToolSessionContext) -> TrailResult<()> {
        let Some(inventory) = self.platform.camera_registry.inventory() else { return Ok(()) };
        let mut state = inventory.authorization();
        if state == HostCameraAuthorizationState::NotDetermined {
            state = first_answer(inventory.clone()).await;
        }
        let (message, retryable, reason) = match state {
            HostCameraAuthorizationState::Authorized | HostCameraAuthorizationState::NotApplicable => return Ok(()),
            HostCameraAuthorizationState::NotDetermined => (
                "Trail is asking macOS for access to the Mac camera. Answer the prompt, then choose the webcam again."
                    .to_owned(),
                true,
                Some("host_camera_authorization_prompted"),
            ),
            HostCameraAuthorizationState::Denied | HostCameraAuthorizationState::Restricted => (
                format!(
                    "Trail has no access to the Mac camera ({}). Allow it in System Settings, Privacy & Security, \
                     Camera.",
                    state.as_str()
                ),
                false,
                None,
            ),
        };
        let mut error = TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
            .retryable(retryable)
            .detail("operation", "set")
            .detail("source", CameraSourceKind::Webcam.as_str())
            .detail("authorization", state.as_str());
        if let Some(reason) = reason {
            error = error.detail("reason", reason);
        }
        Err(error.detail("deviceId", context.device_id().as_str()))
    }
}

/// The grant if the user decides within the grace, `NotDetermined` otherwise. The request keeps
/// running (its prompt stays on screen) after this returns.
async fn first_answer(inventory: Arc<dyn HostCameraInventory>) -> HostCameraAuthorizationState {
    let request = tokio::spawn(async move { inventory.request_authorization_if_needed().await });
    match tokio::time::timeout(PROMPT_GRACE, request).await {
        Ok(Ok(state)) => state,
        Ok(Err(error)) => {
            LOG.debug("The host camera authorization request failed", &[("error", LogValue::private(&error))]);
            HostCameraAuthorizationState::NotDetermined
        }
        Err(_) => HostCameraAuthorizationState::NotDetermined,
    }
}
