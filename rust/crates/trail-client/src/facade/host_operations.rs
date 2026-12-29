//! The operations of the Mac's own daemon: devices and Sessions, applications, the screen as
//! pictures and as elements, scrolling and waiting.

use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use futures_util::StreamExt as _;
use trail_api as api;
use trail_base::TrailErrorCode;
use trail_client_models::{
    ApplicationDetails, ApplicationExport, ApplicationLaunchOptions, ApplicationList, ApplicationOperationReceipt,
    CompletionOptions, DaemonShutdownResult, DeviceDeleteReceipt, DeviceDescriptor, DeviceEnvironment,
    DeviceForgetReceipt, DeviceList, DeviceObservedState, DeviceOrientationChangeResult, DevicePresentationResult,
    DeviceRotationLockResult, DeviceShellFrameDiagnosisReport, DeviceShellFrameRepairReport, ElementWaitCondition,
    HostReadinessReport, InputCompletionPolicy, ObservationReference, PerceptionSnapshot, ProtectedScreen,
    ProtectedScreenResult, ScreenCapture, ScrollDirection, ScrollRequest, ScrollResult, SessionList,
    SessionProbeResult, SynchronizationLimits, SynchronizationMode, SynchronizationResult, SynchronizationWaitResult,
    ToolCapabilityReport, TrailProtocolVersion, VisualObservationReference, screen_capture,
};
use trail_logging::{Area, LogValue, Logger};

use super::{invalid_argument, mapped, protocol_mismatch, require_projection, send, validate_resolved_device_id};
use crate::channel::model_error;
use crate::wire::{BinaryResponse, LONG_REQUEST_TIMEOUT};
use crate::{DaemonStatus, TrailClient, TrailClientError, TrailClientResult, TrailProgress};

static SHUTDOWN_LOG: Logger = Logger::new(Area::Client, "device-shutdown");

/// Most devices shut down at once: each one saves its own state first, so a few in parallel are
/// faster than one by one, and the host is not flooded by many.
const CONCURRENT_DEVICE_SHUTDOWNS: usize = 3;

/// Told the names of the devices still shutting down, on every change.
pub type ShutdownProgress = Arc<dyn Fn(&[String]) + Send + Sync>;

/// What an application operation does, and the arguments only that operation takes.
enum Operation<'a> {
    Select(&'a str),
    Install(String),
    Uninstall(&'a str),
    Launch(Option<&'a str>, &'a ApplicationLaunchOptions),
    Activate(Option<&'a str>),
    Terminate(Option<&'a str>),
    Reset(Option<&'a str>),
    ClearData(Option<&'a str>),
    OpenUrl(&'a str),
}

/// `path` as an absolute path without `.` and `..`, without reading the file system.
fn standardized(path: &Path) -> PathBuf {
    let absolute = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
    let mut result = PathBuf::new();
    for component in absolute.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                result.pop();
            }
            other => result.push(other),
        }
    }
    result
}

fn has_scheme(url: &str) -> bool {
    url.split_once(':').is_some_and(|(scheme, _)| {
        scheme.starts_with(|first: char| first.is_ascii_alphabetic())
            && scheme.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
    })
}

fn shutdown_error(mut failures: Vec<DeviceDescriptor>) -> TrailClientError {
    failures.sort_by(|left, right| left.name.cmp(&right.name));
    let names = failures.iter().map(|device| device.name.as_str()).collect::<Vec<_>>().join(", ");
    let mut error = TrailClientError::new(
        TrailErrorCode::HostTransportUnavailable,
        format!("These devices did not shut down, so the Trail daemon is still running: {names}."),
    )
    .retryable(true);
    for device in failures {
        error = error.detail("failedDevice", device.name).detail("failedDeviceId", device.device_id);
    }
    error
}

fn wire_direction(direction: ScrollDirection) -> api::ScrollDirection {
    match direction {
        ScrollDirection::Auto => api::ScrollDirection::Auto,
        ScrollDirection::Up => api::ScrollDirection::Up,
        ScrollDirection::Down => api::ScrollDirection::Down,
        ScrollDirection::Left => api::ScrollDirection::Left,
        ScrollDirection::Right => api::ScrollDirection::Right,
    }
}

impl TrailClient {
    /// Stops the running daemon after shutting down every started simulator and emulator it sees.
    /// Physical devices stay on: Trail never stops real hardware, so they neither get a stop nor
    /// block the shutdown. Never starts a daemon (`None`: none was running).
    ///
    /// A device that fails is tried once more; one that turns out off afterwards counts as shut
    /// down. When some still fail, every other device has been given its turn, the daemon stays up
    /// and the error names them: `host_transport_unavailable` with one `failedDevice` and one
    /// `failedDeviceId` detail per device.
    pub async fn shutdown_daemon_and_devices(
        &self,
        on_progress: Option<ShutdownProgress>,
    ) -> TrailClientResult<Option<DaemonShutdownResult>> {
        if !matches!(self.daemon_status().await, DaemonStatus::Running(_)) {
            return Ok(None);
        }
        let started: Vec<DeviceDescriptor> = self
            .devices()
            .await?
            .devices
            .into_iter()
            .filter(|device| {
                device.observed_state == DeviceObservedState::Started
                    && device.environment != DeviceEnvironment::Physical
            })
            .collect();
        let pending = Mutex::new(Vec::<String>::new());
        let change = |apply: &dyn Fn(&mut Vec<String>)| {
            let mut names = pending.lock().unwrap_or_else(PoisonError::into_inner);
            apply(&mut names);
            if let Some(report) = &on_progress {
                report(&names);
            }
        };
        let change = &change;
        let failures: Vec<DeviceDescriptor> = futures_util::stream::iter(started)
            .map(|device| async move {
                change(&|names| names.push(device.name.clone()));
                let failed = !self.shut_down_once(&device).await;
                change(&|names| {
                    if let Some(index) = names.iter().position(|name| *name == device.name) {
                        names.remove(index);
                    }
                });
                failed.then_some(device)
            })
            .buffer_unordered(CONCURRENT_DEVICE_SHUTDOWNS)
            .filter_map(std::future::ready)
            .collect()
            .await;
        if !failures.is_empty() {
            return Err(shutdown_error(failures));
        }
        self.shutdown_daemon().await?.map(mapped).transpose()
    }

    /// One device: stop it, once more when that failed, then trust what the device reports.
    async fn shut_down_once(&self, device: &DeviceDescriptor) -> bool {
        for attempt in 1..=2_i64 {
            let Err(error) = self.stop_device_request(&device.device_id).await else { return true };
            SHUTDOWN_LOG.warning(
                "Device shutdown failed",
                &[
                    ("device", LogValue::id(&device.device_id)),
                    ("attempt", LogValue::public(attempt)),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
        match self.devices().await {
            Ok(list) => list
                .devices
                .iter()
                .any(|now| now.device_id == device.device_id && now.observed_state == DeviceObservedState::Stopped),
            Err(error) => {
                SHUTDOWN_LOG
                    .debug("Reading the devices after a failed shutdown failed", &[("error", LogValue::error(&error))]);
                false
            }
        }
    }

    pub async fn devices(&self) -> TrailClientResult<DeviceList> {
        mapped(send!(self, list_devices))
    }

    /// `host_readiness` from the daemon already running, or `None`: it never starts one.
    pub async fn existing_daemon_host_readiness(&self) -> TrailClientResult<Option<HostReadinessReport>> {
        let answer = self
            .with_existing_endpoint(|endpoint| async move { self.wire(endpoint).get_host_readiness().await })
            .await?;
        answer.map(mapped).transpose()
    }

    /// `devices` from the daemon already running, or `None`: it never starts one.
    pub async fn existing_daemon_devices(&self) -> TrailClientResult<Option<DeviceList>> {
        let answer =
            self.with_existing_endpoint(|endpoint| async move { self.wire(endpoint).list_devices().await }).await?;
        answer.map(mapped).transpose()
    }

    /// Runs bounded, read-only provider Doctor probes through the daemon.
    pub async fn host_readiness(&self) -> TrailClientResult<HostReadinessReport> {
        mapped(send!(self, get_host_readiness))
    }

    /// Removes a physical device from what Trail remembers; it is remembered again the next time it
    /// is connected. Refused for a virtual device and while this Trail uses the device.
    pub async fn forget_device(&self, device_id: &str) -> TrailClientResult<DeviceForgetReceipt> {
        self.validate_operation_identity(device_id)?;
        mapped(send!(self, forget_device, api::DeviceForgetRequest { device_id: device_id.to_owned() }))
    }

    /// Turns a virtual device off when it is on, then deletes it from the host. Irreversible.
    pub async fn delete_device(&self, device_id: &str) -> TrailClientResult<DeviceDeleteReceipt> {
        self.validate_operation_identity(device_id)?;
        mapped(send!(self, delete_device, api::DeviceDeleteRequest { device_id: device_id.to_owned() }))
    }

    pub async fn sessions(&self) -> TrailClientResult<SessionList> {
        mapped(send!(self, list_sessions))
    }

    pub async fn probe_session(&self, device_id: &str) -> TrailClientResult<SessionProbeResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::SessionProbeRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, probe_session, request))
    }

    /// The screen the device keeps out of every capture now, or `None` when nothing is protected.
    pub async fn protected_screen(&self, device_id: &str) -> TrailClientResult<Option<ProtectedScreen>> {
        Ok(self.protected_screen_result(device_id).await?.protected_screen)
    }

    /// `protected_screen` with the Session identity and response metadata.
    pub async fn protected_screen_result(&self, device_id: &str) -> TrailClientResult<ProtectedScreenResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::OutputRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, get_protected_screen, request))
    }

    /// The device's own "rotate automatically" setting: whether the guest follows its sensor,
    /// whether Trail changed it and the turns it is locked at.
    pub async fn device_rotation_lock(&self, device_id: &str) -> TrailClientResult<DeviceRotationLockResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::OutputRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, get_device_rotation_lock, request))
    }

    /// Holds the device in `orientation`, foldable or not.
    pub async fn change_device_orientation(
        &self,
        device_id: &str,
        orientation: api::DevicePhysicalOrientation,
    ) -> TrailClientResult<DeviceOrientationChangeResult> {
        use api::DevicePhysicalOrientation::{LandscapeLeft, LandscapeRight, Portrait, PortraitUpsideDown};
        self.validate_operation_identity(device_id)?;
        if !matches!(orientation, Portrait | PortraitUpsideDown | LandscapeLeft | LandscapeRight) {
            return Err(invalid_argument(
                "A device can be held only portrait, portraitUpsideDown, landscapeLeft or landscapeRight.",
            ));
        }
        let request = api::DeviceOrientationChangeRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            orientation,
        };
        mapped(send!(self, change_device_orientation, request))
    }

    /// Explicitly shows the device in the platform's simulator application. Trail never does this
    /// implicitly.
    pub async fn present_device(&self, device_id: &str) -> TrailClientResult<DevicePresentationResult> {
        self.validate_operation_identity(device_id)?;
        mapped(send!(self, present_device, api::DevicePresentationRequest { device_id: device_id.to_owned() }))
    }

    pub async fn tool_capabilities(&self, device_id: &str) -> TrailClientResult<ToolCapabilityReport> {
        self.validate_operation_identity(device_id)?;
        let request = api::ToolCapabilitiesRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        let report: ToolCapabilityReport = mapped(send!(self, list_tool_capabilities, request))?;
        validate_resolved_device_id(&report.device_id, "tools.capabilities")?;
        Ok(report)
    }

    pub async fn list_applications(&self, device_id: &str) -> TrailClientResult<ApplicationList> {
        self.validate_operation_identity(device_id)?;
        let request = api::ApplicationContextRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, list_applications, request))
    }

    pub async fn select_application(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.perform_application_operation(device_id, Operation::Select(application_id)).await
    }

    pub async fn install_application(
        &self,
        device_id: &str,
        bundle: &Path,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        let path = standardized(bundle).to_string_lossy().into_owned();
        TrailProgress::stage(
            "Installing the app",
            None,
            self.perform_application_operation(device_id, Operation::Install(path)),
        )
        .await
    }

    pub async fn uninstall_application(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.perform_application_operation(device_id, Operation::Uninstall(application_id)).await
    }

    pub async fn launch_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        options: &ApplicationLaunchOptions,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.perform_application_operation(device_id, Operation::Launch(application_id, options)).await
    }

    pub async fn activate_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.perform_application_operation(device_id, Operation::Activate(application_id)).await
    }

    pub async fn terminate_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.perform_application_operation(device_id, Operation::Terminate(application_id)).await
    }

    pub async fn reset_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.perform_application_operation(device_id, Operation::Reset(application_id)).await
    }

    /// Quits the app and erases its data; it stays installed and closed.
    pub async fn clear_application_data(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.perform_application_operation(device_id, Operation::ClearData(application_id)).await
    }

    /// One app's details; the data size only when asked for, since it walks the data.
    pub async fn application_details(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        include_data_size: bool,
    ) -> TrailClientResult<ApplicationDetails> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = application_id {
            self.validate_application_identity(application_id)?;
        }
        let request = api::ApplicationDetailsRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.map(str::to_owned),
            include_data_size: include_data_size.then_some(true),
        };
        mapped(send!(self, get_application_details, request))
    }

    /// Copies the installed app into `destination`, a folder on this Mac.
    pub async fn export_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        destination: &Path,
    ) -> TrailClientResult<ApplicationExport> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = application_id {
            self.validate_application_identity(application_id)?;
        }
        let request = api::ApplicationExportRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.map(str::to_owned),
            destination: standardized(destination).to_string_lossy().into_owned(),
        };
        mapped(send!(self, export_application, request))
    }

    pub async fn open_url(&self, device_id: &str, url: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        if !has_scheme(url) {
            return Err(
                invalid_argument("Application URL must be absolute and include a scheme.").detail("field", "url")
            );
        }
        self.perform_application_operation(device_id, Operation::OpenUrl(url)).await
    }

    async fn perform_application_operation(
        &self,
        device_id: &str,
        operation: Operation<'_>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.validate_operation_identity(device_id)?;
        match &operation {
            Operation::Select(application_id) | Operation::Uninstall(application_id) => {
                self.validate_application_identity(application_id)?;
            }
            Operation::Launch(application_id, _)
            | Operation::Activate(application_id)
            | Operation::Terminate(application_id)
            | Operation::Reset(application_id)
            | Operation::ClearData(application_id) => {
                if let Some(application_id) = application_id {
                    self.validate_application_identity(application_id)?;
                }
            }
            Operation::Install(_) | Operation::OpenUrl(_) => {}
        }
        let mut request = api::ApplicationOperationRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            operation: api::ApplicationOperation::Select,
            application_id: None,
            bundle_path: None,
            url: None,
            relaunch: None,
            arguments: None,
        };
        let owned = |value: Option<&str>| value.map(str::to_owned);
        // An install copies the whole package to the device, longer than an ordinary request.
        let long = matches!(operation, Operation::Install(_));
        request.operation = match operation {
            Operation::Select(value) => {
                request.application_id = owned(Some(value));
                api::ApplicationOperation::Select
            }
            Operation::Install(path) => {
                request.bundle_path = Some(path);
                api::ApplicationOperation::Install
            }
            Operation::Uninstall(value) => {
                request.application_id = owned(Some(value));
                api::ApplicationOperation::Uninstall
            }
            Operation::Launch(value, options) => {
                request.application_id = owned(value);
                request.relaunch = Some(options.relaunch);
                request.arguments = Some(options.arguments.clone());
                api::ApplicationOperation::Launch
            }
            Operation::Activate(value) => {
                request.application_id = owned(value);
                api::ApplicationOperation::Activate
            }
            Operation::Terminate(value) => {
                request.application_id = owned(value);
                api::ApplicationOperation::Terminate
            }
            Operation::Reset(value) => {
                request.application_id = owned(value);
                api::ApplicationOperation::Reset
            }
            Operation::ClearData(value) => {
                request.application_id = owned(value);
                api::ApplicationOperation::ClearData
            }
            Operation::OpenUrl(value) => {
                request.url = owned(Some(value));
                api::ApplicationOperation::OpenUrl
            }
        };
        let response = self
            .call(|wire| {
                let request = &request;
                let wire = if long { wire.with_timeout(LONG_REQUEST_TIMEOUT) } else { wire };
                async move { wire.perform_application_operation(request).await }
            })
            .await?;
        let receipt: ApplicationOperationReceipt = mapped(response)?;
        validate_resolved_device_id(&receipt.device_id, "application.operation")?;
        Ok(receipt)
    }

    /// Why the device has, or lacks, its physical shell. Read-only; works while it is stopped.
    pub async fn diagnose_device_frame(&self, device_id: &str) -> TrailClientResult<DeviceShellFrameDiagnosisReport> {
        self.validate_operation_identity(device_id)?;
        let request = api::OutputRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, diagnose_device_frame, request))
    }

    /// Rewrites the device's host configuration so it has its shell. Only `confirm` writes;
    /// otherwise the report carries the plan. Call it only when the person asked for the repair.
    pub async fn repair_device_frame(
        &self,
        device_id: &str,
        confirm: bool,
    ) -> TrailClientResult<DeviceShellFrameRepairReport> {
        self.validate_operation_identity(device_id)?;
        let request = api::DeviceShellFrameRepairRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            confirm: Some(confirm),
        };
        mapped(send!(self, repair_device_frame, request))
    }

    /// The screen as it is now, to look at; nothing is saved (a Capture keeps an image).
    pub async fn capture_screen_image(&self, device_id: &str) -> TrailClientResult<ScreenCapture> {
        self.validate_operation_identity(device_id)?;
        let request = api::OutputRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        let response: BinaryResponse = send!(self, capture_screen_image, request);
        let header = |name: &str| response.header(name);
        screen_capture(header, response.body.clone(), TrailProtocolVersion::CURRENT).map_err(model_error)
    }

    /// Scroll the device to capture a list. A partial PNG includes the reason capture stopped.
    pub async fn full_page_screenshot(
        &self,
        device_id: &str,
        request: ScrollRequest,
    ) -> TrailClientResult<trail_client_models::FullPageScreenshot> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = &request.application_id {
            self.validate_application_identity(application_id)?;
        }
        let body = api::FullPageScreenshotRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: request.application_id,
            within: request.within.as_ref().map(Into::into),
            max_pages: Some(request.max_swipes),
            timeout_ms: Some(i64::try_from(request.timeout_milliseconds).unwrap_or(i64::MAX)),
        };
        let response: BinaryResponse = send!(self, capture_full_page_screenshot, body);
        let mismatch = || protocol_mismatch("The full-page screenshot or its scroll details are invalid.");
        let pages = response
            .header("X-Trail-Page-Count")
            .and_then(|count| count.parse::<u32>().ok())
            .filter(|&count| count > 0 && i64::from(count) <= request.max_swipes)
            .ok_or_else(mismatch)?;
        let stop = response
            .header("X-Trail-Page-Stop")
            .filter(|stop| matches!(stop.as_str(), "end" | "maxPages" | "timeout" | "size"))
            .ok_or_else(mismatch)?;
        let restored =
            response.header("X-Trail-Position-Restored").and_then(|value| value.parse().ok()).ok_or_else(mismatch)?;
        if response.content_type() != Some("image/png") || !response.body.starts_with(b"\x89PNG\r\n\x1a\n") {
            return Err(mismatch());
        }
        Ok(trail_client_models::FullPageScreenshot { png: response.body, pages, stop, restored })
    }

    pub async fn capture_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<PerceptionSnapshot> {
        self.perception_snapshot(device_id, application_id, false, &[]).await
    }

    /// The agent projection; `include` adds the layers its lean default leaves out: the keyboard's
    /// keys, and off-screen elements as elements that say their side.
    pub async fn capture_agent_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        include: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        self.perception_snapshot(device_id, application_id, true, include).await
    }

    async fn perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        agent: bool,
        include: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = application_id {
            self.validate_application_identity(application_id)?;
        }
        let layers: Vec<api::PerceptionLayer> = [api::PerceptionLayer::Keyboard, api::PerceptionLayer::Offscreen]
            .into_iter()
            .filter(|layer| include.contains(layer))
            .collect();
        let request = api::PerceptionSnapshotRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.map(str::to_owned),
            projection: agent.then_some(api::PerceptionProjection::Agent),
            include: (!layers.is_empty()).then_some(layers),
        };
        let snapshot: PerceptionSnapshot = mapped(send!(self, capture_perception_snapshot, request))?;
        require_projection(Some(&snapshot), agent)?;
        if let Some(requested) = application_id
            && snapshot.application_id != requested
        {
            return Err(protocol_mismatch("The daemon returned perception for a different application.")
                .detail("requested", requested)
                .detail("received", snapshot.application_id));
        }
        Ok(snapshot)
    }

    /// Scrolls until `request.until` qualifies, or one page without it. One algorithm in the daemon
    /// for every surface. Failures carry `swipes` and `direction` in the error details.
    pub async fn scroll(&self, device_id: &str, request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        self.scroll_with(device_id, request, false).await
    }

    /// `scroll` with the agent's compact snapshot projection.
    pub async fn scroll_agent(&self, device_id: &str, request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        self.scroll_with(device_id, request, true).await
    }

    async fn scroll_with(
        &self,
        device_id: &str,
        request: ScrollRequest,
        agent: bool,
    ) -> TrailClientResult<ScrollResult> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = &request.application_id {
            self.validate_application_identity(application_id)?;
        }
        let total_seconds = std::time::Duration::from_millis(request.timeout_milliseconds).as_secs_f64();
        TrailProgress::stage("Scrolling", Some(total_seconds), async {
            let wire_request = api::ScrollRequest {
                device_id: device_id.to_owned(),
                client_kind: self.client_kind,
                client_instance_id: self.client_instance_id.clone(),
                application_id: request.application_id.clone(),
                until: request.until.as_ref().map(Into::into),
                direction: Some(wire_direction(request.direction)),
                within: request.within.as_ref().map(Into::into),
                max_swipes: Some(request.max_swipes),
                timeout_ms: Some(i64::try_from(request.timeout_milliseconds).unwrap_or(i64::MAX)),
                perception_projection: agent.then_some(api::PerceptionProjection::Agent),
                expect_screen_reader: request.expect_screen_reader.map(Into::into),
            };
            let result: ScrollResult = mapped(send!(self, scroll_until, wire_request))?;
            require_projection(result.terminal_snapshot.as_ref(), agent)?;
            Ok(result)
        })
        .await
    }

    pub async fn wait_for_synchronization(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        policy: InputCompletionPolicy,
        baseline: Option<ObservationReference>,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.wait_for_screen(device_id, application_id, &policy, baseline.as_ref(), None, false).await
    }

    /// `wait_for_synchronization` with a visual baseline, or the agent's compact projection.
    pub async fn wait_for_screen(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        policy: &InputCompletionPolicy,
        baseline: Option<&ObservationReference>,
        visual_baseline: Option<&VisualObservationReference>,
        agent_evidence: bool,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = application_id {
            self.validate_application_identity(application_id)?;
        }
        if matches!(policy.mode, SynchronizationMode::Dispatch | SynchronizationMode::Element) {
            return Err(invalid_argument(
                "An explicit wait requires change or settled mode; element waits use waitForElement.",
            ));
        }
        if policy.application_id.is_some() && policy.application_id.as_deref() != application_id {
            return Err(invalid_argument("Wait application identifiers must agree."));
        }
        if let (Some(baseline), Some(application_id)) = (baseline, application_id)
            && baseline.application_id != application_id
        {
            return Err(invalid_argument("The wait baseline belongs to a different application."));
        }
        if let (Some(baseline), Some(visual)) = (baseline, visual_baseline)
            && baseline.device_id != visual.device_id
        {
            return Err(invalid_argument("The semantic and visual wait baselines belong to different devices."));
        }
        let stage = if policy.mode == SynchronizationMode::Settled {
            "Waiting for the screen to settle"
        } else {
            "Waiting for the screen to change"
        };
        let total_seconds = std::time::Duration::from_millis(policy.timeout_milliseconds).as_secs_f64();
        TrailProgress::stage(
            stage,
            Some(total_seconds),
            self.synchronization_wait(
                device_id,
                application_id,
                policy,
                (baseline, visual_baseline),
                None,
                agent_evidence,
            ),
        )
        .await
    }

    /// Waits for one element condition: the element is read where the tap resolves it, with the same
    /// query and the tolerant fallback. A wait that timed out or failed carries the last state seen.
    pub async fn wait_for_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.element_wait(
            device_id,
            application_id,
            &condition,
            timeout_milliseconds,
            poll_interval_milliseconds,
            false,
        )
        .await
    }

    /// `wait_for_element` with the agent's compact snapshot projection.
    pub async fn wait_for_agent_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.element_wait(device_id, application_id, &condition, timeout_milliseconds, poll_interval_milliseconds, true)
            .await
    }

    async fn element_wait(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: &ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
        agent_evidence: bool,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = application_id {
            self.validate_application_identity(application_id)?;
        }
        let mut options = CompletionOptions::new(SynchronizationMode::Element);
        options.application_id = application_id.map(str::to_owned);
        options.timeout_milliseconds = timeout_milliseconds;
        options.poll_interval_milliseconds = poll_interval_milliseconds;
        options.quiet_window_milliseconds =
            SynchronizationLimits::DEFAULT_QUIET_WINDOW_MILLISECONDS.min(timeout_milliseconds);
        let policy = InputCompletionPolicy::new(options).map_err(model_error)?;
        TrailProgress::stage(
            &format!("Waiting for the element ({})", condition.until.as_str()),
            Some(std::time::Duration::from_millis(timeout_milliseconds).as_secs_f64()),
            self.synchronization_wait(
                device_id,
                application_id,
                &policy,
                (None, None),
                Some(condition),
                agent_evidence,
            ),
        )
        .await
    }

    async fn synchronization_wait(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        policy: &InputCompletionPolicy,
        (baseline, visual_baseline): (Option<&ObservationReference>, Option<&VisualObservationReference>),
        element: Option<&ElementWaitCondition>,
        agent_evidence: bool,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        let request = api::SynchronizationWaitRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.map(str::to_owned),
            policy: policy.into(),
            baseline: baseline.map(Into::into),
            visual_baseline: visual_baseline.map(Into::into),
            perception_projection: agent_evidence.then_some(api::PerceptionProjection::Agent),
            element: element.map(Into::into),
        };
        let result: SynchronizationWaitResult = mapped(send!(self, wait_for_synchronization, request))?;
        check_one_request(&result.synchronization, application_id, baseline, visual_baseline)?;
        require_projection(result.synchronization.terminal_snapshot.as_deref(), agent_evidence)?;
        Ok(result)
    }
}

/// Every reference of one wait names the same device, and the application the wait asked for.
fn check_one_request(
    synchronization: &SynchronizationResult,
    application_id: Option<&str>,
    baseline: Option<&ObservationReference>,
    visual_baseline: Option<&VisualObservationReference>,
) -> TrailClientResult<()> {
    let snapshot = synchronization.terminal_snapshot.as_deref();
    let mut devices = [
        baseline.map(|reference| &reference.device_id),
        visual_baseline.map(|reference| &reference.device_id),
        synchronization.baseline.as_ref().map(|reference| &reference.device_id),
        snapshot.map(|snapshot| &snapshot.device_id),
        synchronization.visual_baseline.as_ref().map(|reference| &reference.device_id),
        synchronization.terminal_visual_observation.as_ref().map(|reference| &reference.device_id),
    ]
    .into_iter()
    .flatten();
    let one_device = devices.next().is_none_or(|first| devices.all(|other| other == first));
    let one_application = application_id.is_none_or(|expected| {
        let of_baseline = synchronization.baseline.as_ref().map(|reference| reference.application_id.as_str());
        let of_snapshot = snapshot.map(|snapshot| snapshot.application_id.as_str());
        [of_baseline, of_snapshot].into_iter().flatten().all(|received| received == expected)
    });
    if !one_device || !one_application {
        return Err(protocol_mismatch("The daemon returned synchronization for a different request."));
    }
    Ok(())
}
