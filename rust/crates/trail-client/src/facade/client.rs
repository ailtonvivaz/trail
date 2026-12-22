//! Device lifecycle, the hinge and rotation of a device, its screen's shape and input. The screen
//! stream, the Session hold and the observations are with their channels.

use std::path::{Path, PathBuf};

use futures_util::{StreamExt as _, TryStreamExt as _};
use sha2::{Digest as _, Sha256};
use trail_api as api;
use trail_base::{OnDrop, TrailErrorCode};
use trail_client_models::{
    ActionReceipt, ApplicationTarget, DeviceFoldChangeResult, DeviceFoldResult, DeviceFoldTarget, DeviceFrame,
    DeviceFrameReference, DeviceModelDescriptor, DeviceRestartReceipt, DeviceRotationLockResult, DeviceStartReceipt,
    DeviceStopReceipt, DeviceTakeOverReceipt, ElementInputAction, InputAction, InputCompletionPolicy, ScreenInfo,
    SynchronizationMode, check_device_model_chunk,
};
use trail_logging::{Area, LogValue, Logger};

use super::{invalid_argument, mapped, protocol_mismatch, require_projection, send, validate_resolved_device_id};
use crate::channel::model_error;
use crate::wire::BinaryResponse;
use crate::{TrailClient, TrailClientError, TrailClientResult, TrailProgress};

static LOG: Logger = Logger::new(Area::Client, "device-model");

/// The largest chunk of a device model one request reads.
const MAXIMUM_CHUNK_BYTES: i64 = 4 * 1_024 * 1_024;
/// How many layers of a device frame are downloaded at once.
const CONCURRENT_LAYERS: usize = 3;

/// What an input action asks for beyond the action itself.
#[derive(Debug, Clone)]
pub struct InputOptions {
    /// A canonical lowercase UUID; a new one when absent.
    pub action_id: Option<String>,
    pub completion: InputCompletionPolicy,
    pub scroll_into_view: bool,
    pub expect_screen_reader: Option<api::ScreenReaderExpectation>,
    /// Ask for the agent's compact projection of the resulting screen.
    pub agent_evidence: bool,
}

impl Default for InputOptions {
    fn default() -> Self {
        Self {
            action_id: None,
            completion: InputCompletionPolicy::dispatch(),
            scroll_into_view: false,
            expect_screen_reader: None,
            agent_evidence: false,
        }
    }
}

/// Checks that the way an action is waited for can follow that action.
fn validate_completion(completion: &InputCompletionPolicy, action: &InputAction) -> TrailClientResult<()> {
    if completion.mode == SynchronizationMode::Dispatch {
        return Ok(());
    }
    match action {
        InputAction::Element(element) => {
            let application = match element {
                ElementInputAction::Tap { application, .. }
                | ElementInputAction::DoubleTap { application, .. }
                | ElementInputAction::LongPress { application, .. }
                | ElementInputAction::Type { application, .. }
                | ElementInputAction::Fill { application, .. }
                | ElementInputAction::MultiTouch { application, .. } => application,
            };
            if let (ApplicationTarget::Identifier(action_application), Some(requested)) =
                (application, &completion.application_id)
                && requested != action_application
            {
                return Err(invalid_argument("Input and synchronization application identifiers must agree."));
            }
        }
        InputAction::Physical(_) => {
            if completion.signal.includes_semantic() && completion.application_id.is_none() {
                return Err(invalid_argument("Synchronized physical input requires an application identifier."));
            }
        }
    }
    Ok(())
}

impl TrailClient {
    /// `cold_boot` powers the device on instead of restoring its saved boot snapshot.
    pub async fn start_device(&self, device_id: &str, cold_boot: bool) -> TrailClientResult<DeviceStartReceipt> {
        self.validate_operation_identity(device_id)?;
        self.with_device_progress("Starting the device", "The device is booting", device_id, async {
            let request =
                api::DeviceStartRequest { device_id: device_id.to_owned(), cold_boot: cold_boot.then_some(true) };
            mapped(send!(self, start_device, request))
        })
        .await
    }

    pub async fn stop_device(&self, device_id: &str) -> TrailClientResult<DeviceStopReceipt> {
        self.validate_operation_identity(device_id)?;
        TrailProgress::stage("Stopping the device", None, self.stop_device_request(device_id)).await
    }

    pub(super) async fn stop_device_request(&self, device_id: &str) -> TrailClientResult<DeviceStopReceipt> {
        mapped(send!(self, stop_device, api::DeviceStopRequest { device_id: device_id.to_owned() }))
    }

    /// Retires the device's Session and restarts it (a stopped device is only started).
    pub async fn restart_device(&self, device_id: &str) -> TrailClientResult<DeviceRestartReceipt> {
        self.validate_operation_identity(device_id)?;
        self.with_device_progress("Restarting the device", "The device is restarting", device_id, async {
            mapped(send!(self, restart_device, api::DeviceRestartRequest { device_id: device_id.to_owned() }))
        })
        .await
    }

    /// Takes the device over from the other Trail on this Mac that drives it. Only at the user's
    /// request: that Trail's Session ends.
    pub async fn take_over_device(&self, device_id: &str) -> TrailClientResult<DeviceTakeOverReceipt> {
        self.validate_operation_identity(device_id)?;
        mapped(send!(self, take_over_device, api::DeviceTakeOverRequest { device_id: device_id.to_owned() }))
    }

    fn output_request(&self, device_id: &str) -> api::OutputRequest {
        api::OutputRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        }
    }

    /// The fold of a foldable device (posture of the lit panel and hinge angle). A single-panel
    /// device fails `capability_unavailable`.
    pub async fn device_fold(&self, device_id: &str) -> TrailClientResult<DeviceFoldResult> {
        self.validate_operation_identity(device_id)?;
        mapped(send!(self, get_device_fold, self.output_request(device_id)))
    }

    /// Turns the rotation automatic (`true`: the sensor decides) or locks it at the rotation the
    /// device has now (`false`). Returns the setting read back. Never performed implicitly.
    pub async fn set_device_rotation_lock(
        &self,
        device_id: &str,
        automatic: bool,
    ) -> TrailClientResult<DeviceRotationLockResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::DeviceRotationLockChangeRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            automatic,
        };
        mapped(send!(self, set_device_rotation_lock, request))
    }

    /// Explicitly moves the hinge of a foldable device. Never performed implicitly. `orientation`
    /// holds the device that way instead of the pose's own.
    pub async fn change_device_fold(
        &self,
        device_id: &str,
        target: DeviceFoldTarget,
        orientation: Option<api::DevicePhysicalOrientation>,
        sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<DeviceFoldChangeResult> {
        self.validate_operation_identity(device_id)?;
        if let DeviceFoldTarget::Angle(degrees) = target
            && !(degrees.is_finite() && (0.0..=180.0).contains(&degrees))
        {
            return Err(invalid_argument("The hinge angle must be within 0...180 degrees."));
        }
        if sweep_milliseconds.is_some_and(|sweep| !(0..=5_000).contains(&sweep)) {
            return Err(invalid_argument("The hinge sweep must be within 0...5000 milliseconds."));
        }
        let (posture, pose, angle_degrees) = match target {
            DeviceFoldTarget::Posture(value) => (Some(value.into()), None, None),
            DeviceFoldTarget::Pose(value) => (None, Some(value.into()), None),
            DeviceFoldTarget::Angle(value) => (None, None, Some(value)),
        };
        let request = api::DeviceFoldChangeRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            posture,
            pose,
            angle_degrees,
            orientation,
            sweep_milliseconds,
        };
        mapped(send!(self, change_device_fold, request))
    }

    pub async fn screen_info(&self, device_id: &str) -> TrailClientResult<ScreenInfo> {
        self.validate_operation_identity(device_id)?;
        mapped(send!(self, get_screen_info, self.output_request(device_id)))
    }

    /// The real, provider-neutral physical frame of one device: geometry and validated bytes, never
    /// platform file paths or asset URLs.
    pub async fn resolve_device_frame(&self, device_id: &str) -> TrailClientResult<DeviceFrame> {
        self.validate_operation_identity(device_id)?;
        let request = self.output_request(device_id);
        self.call(|wire| {
            let request = &request;
            async move {
                let descriptor: DeviceFrameReference = mapped(wire.resolve_device_frame(request).await?)?;
                validate_resolved_device_id(&descriptor.device_id, "deviceFrame.resolve")?;
                let (wire, frame) = (&wire, &descriptor);
                let assets: Vec<Vec<u8>> = futures_util::stream::iter(&descriptor.layers)
                    .map(|layer| async move {
                        let asked = api::DeviceFrameAssetRequest {
                            device_id: frame.device_id.clone(),
                            revision: frame.revision.clone(),
                            sha256: layer.sha256.clone(),
                            client_kind: self.client_kind,
                            client_instance_id: self.client_instance_id.clone(),
                        };
                        let response: BinaryResponse = wire.read_device_frame_asset(&asked).await?;
                        frame.check_asset(layer, |name| response.header(name), &response.body).map_err(model_error)?;
                        Ok::<_, TrailClientError>(response.body)
                    })
                    .buffered(CONCURRENT_LAYERS)
                    .try_collect()
                    .await?;
                descriptor.materialize(assets).map_err(model_error)
            }
        })
        .await
    }

    /// Describes the device's 3D model: content-addressed, never a host path. A device without a
    /// hinge fails `capability_unavailable` (`reason=device_not_foldable`); a foldable whose model
    /// the Mac cannot provide fails the same code with `reason=model_unavailable`.
    pub async fn resolve_device_model(&self, device_id: &str) -> TrailClientResult<DeviceModelDescriptor> {
        self.validate_operation_identity(device_id)?;
        let descriptor: DeviceModelDescriptor =
            mapped(send!(self, resolve_device_model, self.output_request(device_id)))?;
        validate_resolved_device_id(&descriptor.device_id, "deviceModel.resolve")?;
        Ok(descriptor)
    }

    async fn read_device_model_chunk(
        &self,
        descriptor: &DeviceModelDescriptor,
        offset: i64,
        length: i64,
    ) -> TrailClientResult<Vec<u8>> {
        if !(0..descriptor.byte_count).contains(&offset) || !(1..=MAXIMUM_CHUNK_BYTES).contains(&length) {
            return Err(invalid_argument("The device model chunk is out of range."));
        }
        let request = api::DeviceModelAssetRequest {
            device_id: descriptor.device_id.clone(),
            sha256: descriptor.sha256.clone(),
            offset,
            length,
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        let response: BinaryResponse = send!(self, read_device_model_asset, request);
        check_device_model_chunk(|name| response.header(name), &response.body, descriptor, offset, length)
            .map_err(model_error)?;
        Ok(response.body)
    }

    /// Downloads the model `descriptor` names in bounded chunks into a new file in `directory` (the
    /// temporary directory when absent) and returns it; the caller owns and moves it. Size and
    /// sha256 are checked before returning: a mismatch deletes the file and fails
    /// `protocol_mismatch` with `reason=integrity`. A model that changed on the Mac since it was
    /// resolved fails `observation_stale` (`reason=asset_changed`): resolve it again.
    pub async fn download_device_model(
        &self,
        descriptor: &DeviceModelDescriptor,
        directory: Option<&Path>,
    ) -> TrailClientResult<PathBuf> {
        self.validate_operation_identity(&descriptor.device_id)?;
        let canonical = descriptor.sha256.len() == 64
            && descriptor.sha256.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'));
        if !canonical || !(1..=DeviceModelDescriptor::MAXIMUM_BYTE_COUNT).contains(&descriptor.byte_count) {
            return Err(invalid_argument("The device model descriptor is invalid."));
        }
        let directory = directory.map_or_else(std::env::temp_dir, Path::to_path_buf);
        let failed = |error: std::io::Error| {
            TrailClientError::new(TrailErrorCode::Internal, "The device model file could not be created.")
                .detail("directory", directory.display().to_string())
                .detail("cause", error.kind().to_string())
        };
        std::fs::create_dir_all(&directory).map_err(failed)?;
        let destination = directory.join(format!(
            "trail-device-model-{}.{}",
            uuid::Uuid::new_v4(),
            descriptor.format.file_extension()
        ));
        let file = std::fs::File::create_new(&destination).map_err(failed)?;
        // A failed or abandoned download leaves no file.
        let partial = {
            let destination = destination.clone();
            OnDrop::new(move || {
                if let Err(error) = std::fs::remove_file(&destination) {
                    LOG.debug(
                        "Removing a failed device model download failed",
                        &[("path", LogValue::private(destination.display())), ("cause", LogValue::private(error))],
                    );
                }
            })
        };
        self.write_device_model(descriptor, file).await?;
        partial.disarm();
        Ok(destination)
    }

    async fn write_device_model(
        &self,
        descriptor: &DeviceModelDescriptor,
        mut file: std::fs::File,
    ) -> TrailClientResult<()> {
        use std::io::Write as _;
        let integrity = |field: &str| {
            protocol_mismatch("The downloaded device model does not match its descriptor.")
                .detail("reason", "integrity")
                .detail("field", field)
                .detail("sha256", descriptor.sha256.clone())
        };
        let failed = |error: std::io::Error| {
            TrailClientError::new(TrailErrorCode::Internal, "The device model file could not be written.")
                .detail("cause", error.kind().to_string())
        };
        let mut hasher = Sha256::new();
        let mut offset = 0;
        while offset < descriptor.byte_count {
            let length = MAXIMUM_CHUNK_BYTES.min(descriptor.byte_count - offset);
            let data = self.read_device_model_chunk(descriptor, offset, length).await?;
            let read = i64::try_from(data.len()).unwrap_or(i64::MAX);
            if read != length {
                return Err(integrity("chunk.length"));
            }
            hasher.update(&data);
            file.write_all(&data).map_err(failed)?;
            offset += read;
        }
        let digest: String = hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
        if digest != descriptor.sha256 {
            return Err(integrity("sha256"));
        }
        file.sync_all().map_err(failed)
    }

    pub async fn perform_input(
        &self,
        device_id: &str,
        action: InputAction,
        completion: InputCompletionPolicy,
        scroll_into_view: bool,
        expect_screen_reader: Option<api::ScreenReaderExpectation>,
    ) -> TrailClientResult<ActionReceipt> {
        let options = InputOptions { completion, scroll_into_view, expect_screen_reader, ..InputOptions::default() };
        self.perform_input_action(device_id, &action, options).await
    }

    pub async fn perform_input_action(
        &self,
        device_id: &str,
        action: &InputAction,
        options: InputOptions,
    ) -> TrailClientResult<ActionReceipt> {
        self.validate_operation_identity(device_id)?;
        action.validated().map_err(model_error)?;
        if options.scroll_into_view && !matches!(action, InputAction::Element(_)) {
            return Err(
                invalid_argument("scrollIntoView only applies to an element action.").detail("field", "scrollIntoView")
            );
        }
        validate_completion(&options.completion, action)?;
        let action_id = options.action_id.unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
        if uuid::Uuid::parse_str(&action_id).map(|uuid| uuid.to_string()).ok().as_ref() != Some(&action_id) {
            return Err(
                invalid_argument("Input action ID must be a canonical lowercase UUID.").detail("field", "actionId")
            );
        }
        let request = api::InputActionRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            action_id: action_id.clone(),
            action: action.into(),
            completion: (&options.completion).into(),
            perception_projection: options.agent_evidence.then_some(api::PerceptionProjection::Agent),
            scroll_into_view: options.scroll_into_view.then_some(true),
            expect_screen_reader: options.expect_screen_reader,
        };
        let receipt: ActionReceipt = mapped(send!(self, perform_input_action, request))?;
        require_projection(
            receipt.synchronization.as_ref().and_then(|synchronization| synchronization.terminal_snapshot.as_deref()),
            options.agent_evidence,
        )?;
        if receipt.action_id != action_id {
            return Err(protocol_mismatch("The daemon returned an Input receipt for a different request."));
        }
        Ok(receipt)
    }
}
