//! A scripted daemon client and a server over it: a test calls a published tool through `tools/call`
//! and reads both the result and what the daemon was asked.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use futures_util::StreamExt;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, Lines, ReadHalf, WriteHalf};
use tokio::sync::Notify;
use trail_api as api;
use trail_client::{InputOptions, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client::{ScreenGate, TrailObserved, TrailObservedReading};
use trail_client_models::*;
use trail_mcp::client::{Observations, TrailMcpClient};
use trail_mcp::tool_context::ToolContext;
use trail_mcp::{ServerOptions, TrailMcpServer, catalog};

use super::schema;

/// One request the daemon received.
#[derive(Debug, Clone, PartialEq)]
pub enum Invocation {
    PerformInput {
        device_id: String,
        action: InputAction,
        action_id: Option<String>,
        completion: InputCompletionPolicy,
        scroll_into_view: bool,
    },
    ScreenInfo {
        device_id: String,
    },
    CaptureScreenImage {
        device_id: String,
    },
    CapturePerceptionSnapshot {
        device_id: String,
        application_id: Option<String>,
    },
    WaitForSynchronization {
        device_id: String,
        application_id: Option<String>,
        policy: InputCompletionPolicy,
        baseline: Option<ObservationReference>,
        visual_baseline: Option<VisualObservationReference>,
    },
    RunActionBatch {
        device_id: String,
        steps: Vec<TrailActionBatchStep>,
        secrets: BTreeMap<String, String>,
        batch_id: String,
    },
    ReadActionBatch {
        batch_id: String,
    },
    AssertElement {
        device_id: String,
        condition: ElementWaitCondition,
    },
    Devices,
    Sessions,
    ProbeSession {
        device_id: String,
    },
    StartDevice {
        device_id: String,
        cold_boot: bool,
    },
    StopDevice {
        device_id: String,
    },
    RestartDevice {
        device_id: String,
    },
    ResolveDeviceModel {
        device_id: String,
    },
    ListApplications {
        device_id: String,
    },
    ApplicationContext {
        device_id: String,
    },
    SelectApplication {
        device_id: String,
        application_id: String,
    },
    InstallApplication {
        device_id: String,
        bundle: PathBuf,
    },
    UninstallApplication {
        device_id: String,
        application_id: String,
    },
    LaunchApplication {
        device_id: String,
        application_id: Option<String>,
        options: ApplicationLaunchOptions,
    },
    ActivateApplication {
        device_id: String,
        application_id: Option<String>,
    },
    TerminateApplication {
        device_id: String,
        application_id: Option<String>,
    },
    ResetApplication {
        device_id: String,
        application_id: Option<String>,
    },
    ClearApplicationData {
        device_id: String,
        application_id: Option<String>,
    },
    OpenUrl {
        device_id: String,
        url: String,
    },
    ApplicationIconImage {
        device_id: String,
        application_id: String,
    },
    PrepareDevice {
        device_id: String,
    },
    ForgetDevice {
        device_id: String,
    },
    DeleteDevice {
        device_id: String,
    },
    UseDevice {
        device_id: String,
    },
    ReleaseDevice {
        device_id: String,
    },
    TakeOverDevice {
        device_id: String,
    },
    Observe(String),
    ElementWait(ElementWait),
    Scroll {
        device_id: String,
        request: ScrollRequest,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct ElementWait {
    pub device_id: String,
    pub application_id: Option<String>,
    pub condition: ElementWaitCondition,
    pub timeout_milliseconds: u64,
    pub poll_interval_milliseconds: u64,
}

type Script<Arguments, Answer> = Option<Box<dyn Fn(Arguments) -> TrailClientResult<Answer> + Send + Sync>>;

/// What each operation answers. An operation a test did not script is unavailable.
#[derive(Default)]
pub struct Handlers {
    pub perform_input: Script<(String, InputAction), ActionReceipt>,
    pub screen_info: Script<String, ScreenInfo>,
    pub capture_screen_image: Script<String, ScreenCapture>,
    pub capture_perception_snapshot: Script<(String, Option<String>), PerceptionSnapshot>,
    pub wait_for_synchronization: Script<WaitRequest, SynchronizationWaitResult>,
    pub wait_for_element: Script<ElementWait, SynchronizationWaitResult>,
    pub scroll: Script<(String, ScrollRequest), ScrollResult>,
    pub run_action_batch: Script<String, TrailActionBatchResult>,
    pub read_action_batch: Script<String, TrailActionBatchDetail>,
    pub assert_element: Script<ElementWaitCondition, TrailElementAssertion>,
    pub devices: Script<(), DeviceList>,
    pub sessions: Script<(), SessionList>,
    pub probe_session: Script<String, SessionProbeResult>,
    pub start_device: Script<String, DeviceStartReceipt>,
    pub stop_device: Script<String, DeviceStopReceipt>,
    pub restart_device: Script<String, DeviceRestartReceipt>,
    pub resolve_device_model: Script<String, DeviceModelDescriptor>,
    pub list_applications: Script<String, ApplicationList>,
    pub application_context: Script<String, ApplicationContextSnapshot>,
    pub application_icon: Script<String, ApplicationIconResult>,
    /// Every operation on an application that answers a receipt.
    pub application_operation: Script<ApplicationOperation, ApplicationOperationReceipt>,
    pub delete_captures: Script<Vec<String>, CaptureDeleteResult>,
    pub restart_adb_server: Script<(), ()>,
    pub prepare_device: Script<String, DevicePrepareReceipt>,
    pub forget_device: Script<String, DeviceForgetReceipt>,
    pub delete_device: Script<String, DeviceDeleteReceipt>,
    pub use_device: Script<String, DeviceUseReceipt>,
    pub release_device: Script<String, DeviceUseReleaseReceipt>,
    pub take_over_device: Script<String, DeviceTakeOverReceipt>,
    pub write_clipboard: Script<(), ClipboardWriteResult>,
    pub set_location: Script<(String, f64, f64), LocationMutationResult>,
    pub validate_scenario: Script<(), TrailScenarioValidation>,
    /// Takes the device and the Scenario's source.
    pub start_scenario_run: Script<(String, String), TrailScenarioRunStart>,
    /// What each observation yields, by the label of the subscription.
    pub observe: Option<Observe>,
    /// A synchronization wait that never answers; it says when it started and when it was dropped.
    pub hanging_wait: Option<Arc<HangingCall>>,
}

/// What a synchronization wait asked.
pub struct WaitRequest {
    pub device_id: String,
    pub policy: InputCompletionPolicy,
    pub baseline: Option<ObservationReference>,
    pub visual_baseline: Option<VisualObservationReference>,
}

#[derive(Default)]
pub struct HangingCall {
    pub started: Notify,
    pub dropped: Notify,
}

#[derive(Default)]
pub struct FakeDaemon {
    pub handlers: Handlers,
    log: Mutex<Vec<Invocation>>,
}

impl FakeDaemon {
    pub fn new(handlers: Handlers) -> Arc<Self> {
        Arc::new(Self { handlers, log: Mutex::default() })
    }

    pub fn invocations(&self) -> Vec<Invocation> {
        self.log.lock().unwrap().clone()
    }

    fn record(&self, invocation: Invocation) {
        self.log.lock().unwrap().push(invocation);
    }
}

fn scripted<Arguments, Answer>(script: &Script<Arguments, Answer>, arguments: Arguments) -> TrailClientResult<Answer> {
    match script {
        Some(script) => script(arguments),
        None => Err(TrailClientError::new(TrailClientErrorCode::Internal, "The test scripted no answer.")),
    }
}

#[async_trait]
impl TrailMcpClient for FakeDaemon {
    async fn perform_agent_input(
        &self,
        device_id: &str,
        action: &InputAction,
        options: InputOptions,
    ) -> TrailClientResult<ActionReceipt> {
        self.record(Invocation::PerformInput {
            device_id: device_id.to_owned(),
            action: action.clone(),
            action_id: options.action_id,
            completion: options.completion,
            scroll_into_view: options.scroll_into_view,
        });
        scripted(&self.handlers.perform_input, (device_id.to_owned(), action.clone()))
    }

    async fn run_action_batch(
        &self,
        device_id: &str,
        steps: &[TrailActionBatchStep],
        secrets: &BTreeMap<String, String>,
        batch_id: &str,
        _agent_evidence: bool,
    ) -> TrailClientResult<TrailActionBatchResult> {
        self.record(Invocation::RunActionBatch {
            device_id: device_id.to_owned(),
            steps: steps.to_vec(),
            secrets: secrets.clone(),
            batch_id: batch_id.to_owned(),
        });
        scripted(&self.handlers.run_action_batch, device_id.to_owned())
    }

    async fn read_action_batch(&self, batch_id: &str) -> TrailClientResult<TrailActionBatchDetail> {
        self.record(Invocation::ReadActionBatch { batch_id: batch_id.to_owned() });
        scripted(&self.handlers.read_action_batch, batch_id.to_owned())
    }

    async fn assert_element(
        &self,
        device_id: &str,
        _application_id: Option<&str>,
        condition: &ElementWaitCondition,
        _timeout_milliseconds: u64,
        _poll_interval_milliseconds: Option<u64>,
        _agent_evidence: bool,
    ) -> TrailClientResult<TrailElementAssertion> {
        self.record(Invocation::AssertElement { device_id: device_id.to_owned(), condition: condition.clone() });
        scripted(&self.handlers.assert_element, condition.clone())
    }

    async fn devices(&self) -> TrailClientResult<DeviceList> {
        self.record(Invocation::Devices);
        scripted(&self.handlers.devices, ())
    }

    async fn sessions(&self) -> TrailClientResult<SessionList> {
        self.record(Invocation::Sessions);
        scripted(&self.handlers.sessions, ())
    }

    async fn probe_session(&self, device_id: &str) -> TrailClientResult<SessionProbeResult> {
        self.record(Invocation::ProbeSession { device_id: device_id.to_owned() });
        scripted(&self.handlers.probe_session, device_id.to_owned())
    }

    async fn start_device(&self, device_id: &str, cold_boot: bool) -> TrailClientResult<DeviceStartReceipt> {
        self.record(Invocation::StartDevice { device_id: device_id.to_owned(), cold_boot });
        scripted(&self.handlers.start_device, device_id.to_owned())
    }

    async fn stop_device(&self, device_id: &str) -> TrailClientResult<DeviceStopReceipt> {
        self.record(Invocation::StopDevice { device_id: device_id.to_owned() });
        scripted(&self.handlers.stop_device, device_id.to_owned())
    }

    async fn restart_device(&self, device_id: &str) -> TrailClientResult<DeviceRestartReceipt> {
        self.record(Invocation::RestartDevice { device_id: device_id.to_owned() });
        scripted(&self.handlers.restart_device, device_id.to_owned())
    }

    async fn resolve_device_model(&self, device_id: &str) -> TrailClientResult<DeviceModelDescriptor> {
        self.record(Invocation::ResolveDeviceModel { device_id: device_id.to_owned() });
        scripted(&self.handlers.resolve_device_model, device_id.to_owned())
    }

    async fn list_applications(&self, device_id: &str) -> TrailClientResult<ApplicationList> {
        self.record(Invocation::ListApplications { device_id: device_id.to_owned() });
        scripted(&self.handlers.list_applications, device_id.to_owned())
    }

    async fn application_context(&self, device_id: &str) -> TrailClientResult<ApplicationContextSnapshot> {
        self.record(Invocation::ApplicationContext { device_id: device_id.to_owned() });
        scripted(&self.handlers.application_context, device_id.to_owned())
    }

    async fn select_application(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::SelectApplication {
            device_id: device_id.to_owned(),
            application_id: application_id.to_owned(),
        });
        scripted(&self.handlers.application_operation, ApplicationOperation::Select)
    }

    async fn install_application(
        &self,
        device_id: &str,
        bundle: &Path,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::InstallApplication { device_id: device_id.to_owned(), bundle: bundle.to_path_buf() });
        scripted(&self.handlers.application_operation, ApplicationOperation::Install)
    }

    async fn uninstall_application(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::UninstallApplication {
            device_id: device_id.to_owned(),
            application_id: application_id.to_owned(),
        });
        scripted(&self.handlers.application_operation, ApplicationOperation::Uninstall)
    }

    async fn launch_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        options: &ApplicationLaunchOptions,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::LaunchApplication {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
            options: options.clone(),
        });
        scripted(&self.handlers.application_operation, ApplicationOperation::Launch)
    }

    async fn activate_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::ActivateApplication {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
        });
        scripted(&self.handlers.application_operation, ApplicationOperation::Activate)
    }

    async fn terminate_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::TerminateApplication {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
        });
        scripted(&self.handlers.application_operation, ApplicationOperation::Terminate)
    }

    async fn reset_application(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::ResetApplication {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
        });
        scripted(&self.handlers.application_operation, ApplicationOperation::Reset)
    }

    async fn clear_application_data(
        &self,
        device_id: &str,
        application_id: Option<&str>,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::ClearApplicationData {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
        });
        scripted(&self.handlers.application_operation, ApplicationOperation::ClearData)
    }

    async fn open_url(&self, device_id: &str, url: &str) -> TrailClientResult<ApplicationOperationReceipt> {
        self.record(Invocation::OpenUrl { device_id: device_id.to_owned(), url: url.to_owned() });
        scripted(&self.handlers.application_operation, ApplicationOperation::OpenUrl)
    }

    async fn application_icon_image(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ApplicationIconResult> {
        self.record(Invocation::ApplicationIconImage {
            device_id: device_id.to_owned(),
            application_id: application_id.to_owned(),
        });
        scripted(&self.handlers.application_icon, device_id.to_owned())
    }

    fn observe_devices(&self) -> Observations<api::DeviceListResponse> {
        self.observed("devices".to_string(), model)
    }

    fn observe_sessions(&self) -> Observations<api::ObserveSessionsValue> {
        self.observed("sessions".to_string(), model)
    }

    fn observe_application_context(&self, device_id: &str) -> Observations<api::ApplicationContextResponse> {
        self.observed(format!("applicationContext {device_id}"), model)
    }

    fn observe_location_trip(&self, device_id: &str) -> Observations<api::LocationTripStatusResponse> {
        self.observed(format!("locationTrip {device_id}"), model)
    }

    fn observe_captures(&self) -> Observations<api::CaptureListResponse> {
        self.observed("captures".to_string(), model)
    }

    fn observe_command_link(&self) -> Observations<api::ObserveCommandLinkValue> {
        self.observed("commandLink".to_string(), model)
    }

    fn observe_camera(&self, device_id: &str) -> Observations<TrailObservedReading<api::CameraRuntimeHealthResponse>> {
        self.readings(format!("camera {device_id}"))
    }

    fn observe_fold(&self, device_id: &str) -> Observations<TrailObservedReading<api::DeviceFoldResponse>> {
        self.readings(format!("fold {device_id}"))
    }

    fn observe_screen_reader(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::ScreenReaderStateResponse>> {
        self.readings(format!("screenReader {device_id}"))
    }

    fn observe_screen_reader_cursor(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::ScreenReaderReadResponse>> {
        self.readings(format!("cursor {device_id}"))
    }

    fn observe_network_condition(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::NetworkConditionStateResponse>> {
        self.readings(format!("networkCondition {device_id}"))
    }

    fn observe_host_cameras(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::HostCameraCatalogResponse>> {
        self.readings(format!("hostCameras {device_id}"))
    }

    fn observe_screen_geometry(&self, device_id: &str) -> Observations<TrailObservedReading<api::ScreenInfoResponse>> {
        self.readings(format!("screenGeometry {device_id}"))
    }

    fn observe_location(&self, device_id: &str) -> Observations<TrailObservedReading<api::LocationReadbackResponse>> {
        self.readings(format!("location {device_id}"))
    }

    fn observe_network_traffic(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::NetworkTrafficStateResponse>> {
        self.readings(format!("networkTraffic {device_id}"))
    }

    fn observe_biometric_enrollment(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::BiometricEnrollmentResponse>> {
        self.readings(format!("biometricEnrollment {device_id}"))
    }

    fn observe_applications(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::ApplicationListResponse>> {
        self.readings(format!("applications {device_id}"))
    }

    fn observe_regional(&self, device_id: &str) -> Observations<TrailObservedReading<api::RegionalSettingsResponse>> {
        self.readings(format!("regional {device_id}"))
    }

    fn observe_rotation_lock(
        &self,
        device_id: &str,
    ) -> Observations<TrailObservedReading<api::DeviceRotationLockResponse>> {
        self.readings(format!("rotationLock {device_id}"))
    }

    fn observe_app_permissions(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Observations<TrailObservedReading<api::AppPermissionsResponse>> {
        self.readings(format!("permissions {device_id} {application_id}"))
    }

    fn observe_react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> Observations<TrailObservedReading<api::ReactNativeStatusResponse>> {
        self.readings(format!("reactNative {device_id} {application_id}"))
    }

    fn observe_perception(
        &self,
        device_id: &str,
        application_id: &str,
        interval: Option<u64>,
    ) -> Observations<TrailObservedReading<api::PerceptionSnapshotResponse>> {
        self.readings(format!("perception {device_id} {application_id} {}", or_dash(interval)))
    }

    fn observe_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<u32>,
    ) -> Observations<TrailObservedReading<api::PerformanceSampleResponse>> {
        let application = application_id.unwrap_or("-");
        self.readings(format!("performance {device_id} {application} {}", or_dash(process_id)))
    }

    fn observe_simulator_services(
        &self,
        device_id: &str,
        bundle_id: Option<&str>,
    ) -> Observations<TrailObservedReading<api::SimulatorProfileResponse>> {
        self.readings(format!("simulatorServices {device_id} {}", bundle_id.unwrap_or("-")))
    }

    fn observe_accessibility_settings(
        &self,
        device_id: &str,
        mode: api::AccessibilitySettingsReadMode,
    ) -> Observations<TrailObservedReading<api::AccessibilitySettingsResponse>> {
        self.readings(format!("accessibilitySettings {device_id} {}", word(&mode)))
    }

    fn observe_accessibility_tree(
        &self,
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[api::AccessibilityTreeLayer],
        interval: Option<u64>,
    ) -> Observations<TrailObservedReading<api::AccessibilityTreeResponse>> {
        let mut layers: Vec<String> = include.iter().map(word).collect();
        layers.sort();
        self.readings(format!(
            "accessibilityTree {device_id} {} {} {} {}",
            word(&detail),
            application_id.unwrap_or("-"),
            layers.join(","),
            or_dash(interval)
        ))
    }

    fn observe_screen_gate(&self, device_id: &str) -> Observations<ScreenGate> {
        self.observed(format!("screenGate {device_id}"), |value| ScreenGate {
            protected_screen: gate_reading(&value["protectedScreen"]),
            device_lock: gate_reading(&value["deviceLock"]),
            biometric_prompt: gate_reading(&value["biometricPrompt"]),
        })
    }

    async fn prepare_device(&self, device_id: &str) -> TrailClientResult<DevicePrepareReceipt> {
        self.record(Invocation::PrepareDevice { device_id: device_id.to_owned() });
        scripted(&self.handlers.prepare_device, device_id.to_owned())
    }

    async fn forget_device(&self, device_id: &str) -> TrailClientResult<DeviceForgetReceipt> {
        self.record(Invocation::ForgetDevice { device_id: device_id.to_owned() });
        scripted(&self.handlers.forget_device, device_id.to_owned())
    }

    async fn delete_device(&self, device_id: &str) -> TrailClientResult<DeviceDeleteReceipt> {
        self.record(Invocation::DeleteDevice { device_id: device_id.to_owned() });
        scripted(&self.handlers.delete_device, device_id.to_owned())
    }

    async fn use_device(&self, device_id: &str) -> TrailClientResult<DeviceUseReceipt> {
        self.record(Invocation::UseDevice { device_id: device_id.to_owned() });
        scripted(&self.handlers.use_device, device_id.to_owned())
    }

    async fn release_device(&self, device_id: &str) -> TrailClientResult<DeviceUseReleaseReceipt> {
        self.record(Invocation::ReleaseDevice { device_id: device_id.to_owned() });
        scripted(&self.handlers.release_device, device_id.to_owned())
    }

    async fn take_over_device(&self, device_id: &str) -> TrailClientResult<DeviceTakeOverReceipt> {
        self.record(Invocation::TakeOverDevice { device_id: device_id.to_owned() });
        scripted(&self.handlers.take_over_device, device_id.to_owned())
    }

    async fn delete_captures(&self, capture_ids: &[String]) -> TrailClientResult<CaptureDeleteResult> {
        scripted(&self.handlers.delete_captures, capture_ids.to_vec())
    }

    async fn restart_adb_server(&self) -> TrailClientResult<()> {
        scripted(&self.handlers.restart_adb_server, ())
    }

    async fn write_clipboard(&self, _device_id: &str, _text: &str) -> TrailClientResult<ClipboardWriteResult> {
        scripted(&self.handlers.write_clipboard, ())
    }

    async fn set_location(
        &self,
        device_id: &str,
        latitude: f64,
        longitude: f64,
        _place: Option<&LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        scripted(&self.handlers.set_location, (device_id.to_owned(), latitude, longitude))
    }

    async fn validate_scenario(&self, _source: &str, _file_name: &str) -> TrailClientResult<TrailScenarioValidation> {
        scripted(&self.handlers.validate_scenario, ())
    }

    async fn start_scenario_run(
        &self,
        device_id: &str,
        source: &str,
        _file_name: &str,
        _environment: &BTreeMap<String, String>,
        _evidence: TrailScenarioEvidence,
    ) -> TrailClientResult<TrailScenarioRunStart> {
        scripted(&self.handlers.start_scenario_run, (device_id.to_owned(), source.to_owned()))
    }

    async fn screen_info(&self, device_id: &str) -> TrailClientResult<ScreenInfo> {
        self.record(Invocation::ScreenInfo { device_id: device_id.to_owned() });
        scripted(&self.handlers.screen_info, device_id.to_owned())
    }

    async fn capture_screen_image(&self, device_id: &str) -> TrailClientResult<ScreenCapture> {
        self.record(Invocation::CaptureScreenImage { device_id: device_id.to_owned() });
        scripted(&self.handlers.capture_screen_image, device_id.to_owned())
    }

    async fn capture_agent_perception_snapshot(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        _include: &[api::PerceptionLayer],
    ) -> TrailClientResult<PerceptionSnapshot> {
        let application_id = application_id.map(str::to_owned);
        self.record(Invocation::CapturePerceptionSnapshot {
            device_id: device_id.to_owned(),
            application_id: application_id.clone(),
        });
        scripted(&self.handlers.capture_perception_snapshot, (device_id.to_owned(), application_id))
    }

    async fn wait_for_agent_synchronization(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        policy: &InputCompletionPolicy,
        baseline: Option<&ObservationReference>,
        visual_baseline: Option<&VisualObservationReference>,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        self.record(Invocation::WaitForSynchronization {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
            policy: policy.clone(),
            baseline: baseline.cloned(),
            visual_baseline: visual_baseline.cloned(),
        });
        if let Some(hanging) = &self.handlers.hanging_wait {
            let hanging = hanging.clone();
            let _dropped = trail_base::OnDrop::new({
                let hanging = hanging.clone();
                move || hanging.dropped.notify_one()
            });
            hanging.started.notify_one();
            std::future::pending::<()>().await;
        }
        scripted(
            &self.handlers.wait_for_synchronization,
            WaitRequest {
                device_id: device_id.to_owned(),
                policy: policy.clone(),
                baseline: baseline.cloned(),
                visual_baseline: visual_baseline.cloned(),
            },
        )
    }

    async fn wait_for_agent_element(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        condition: ElementWaitCondition,
        timeout_milliseconds: u64,
        poll_interval_milliseconds: u64,
    ) -> TrailClientResult<SynchronizationWaitResult> {
        let wait = ElementWait {
            device_id: device_id.to_owned(),
            application_id: application_id.map(str::to_owned),
            condition,
            timeout_milliseconds,
            poll_interval_milliseconds,
        };
        self.record(Invocation::ElementWait(wait.clone()));
        scripted(&self.handlers.wait_for_element, wait)
    }

    async fn scroll_agent(&self, device_id: &str, request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        self.record(Invocation::Scroll { device_id: device_id.to_owned(), request: request.clone() });
        scripted(&self.handlers.scroll, (device_id.to_owned(), request))
    }
}

/// What a `tools/call` answered.
#[derive(Debug)]
pub struct Outcome {
    pub result: Value,
}

impl Outcome {
    pub fn is_error(&self) -> bool {
        self.result["isError"] == true
    }

    /// The structured content of a call that must have succeeded.
    pub fn output(&self) -> &Value {
        assert!(!self.is_error(), "the call failed: {}", self.text());
        &self.result["structuredContent"]
    }

    /// The text blocks, joined.
    pub fn text(&self) -> String {
        self.result["content"].as_array().into_iter().flatten().filter_map(|content| content["text"].as_str()).collect()
    }

    /// The payload of a call that must have failed.
    pub fn error(&self) -> Value {
        assert!(self.is_error(), "the call succeeded: {}", self.result);
        serde_json::from_str(&self.text()).expect("a failure is one line of JSON")
    }

    /// Asserts the arguments were refused, and returns why.
    pub fn refusal(&self) -> String {
        let error = self.error();
        assert_eq!(error["code"], "invalid_argument", "{error}");
        error["message"].as_str().unwrap().to_owned()
    }
}

/// One initialized server over the whole catalog.
pub struct Server {
    input: WriteHalf<DuplexStream>,
    output: Lines<BufReader<ReadHalf<DuplexStream>>>,
    next_id: u64,
    person: Option<Person>,
    /// The answer to `initialize`.
    pub initialized: Value,
}

/// Answers an elicitation: takes its `params` and returns its result.
pub type Person = Box<dyn FnMut(&Value) -> Value + Send>;

impl Server {
    /// A client that takes elicitation requests and lets `person` answer them.
    pub async fn eliciting(daemon: Arc<FakeDaemon>, person: Person) -> Self {
        let context = ToolContext::new(daemon.clone(), None);
        Self::connect(context, daemon, Some(person)).await
    }

    pub async fn start(daemon: Arc<FakeDaemon>, environment_device_id: Option<&str>) -> Self {
        let context = ToolContext::new(daemon.clone(), environment_device_id.map(str::to_owned));
        Self::over(context, daemon).await
    }

    /// The same, over a context the test prepared.
    pub async fn over(context: ToolContext, daemon: Arc<FakeDaemon>) -> Self {
        Self::connect(context, daemon, None).await
    }

    async fn connect(context: ToolContext, daemon: Arc<FakeDaemon>, person: Option<Person>) -> Self {
        let server = TrailMcpServer::new(catalog::definitions(context), Some(daemon), ServerOptions::default());
        Self::serving(server, person).await
    }

    /// A client over a server the test built.
    pub async fn serving(server: TrailMcpServer, person: Option<Person>) -> Self {
        let (client, served) = tokio::io::duplex(4 * 1024 * 1024);
        let (read, write) = tokio::io::split(served);
        tokio::spawn(server.serve(BufReader::new(read), write));
        let (output, input) = tokio::io::split(client);
        let capabilities = if person.is_some() { json!({ "elicitation": {} }) } else { json!({}) };
        let mut server =
            Self { input, output: BufReader::new(output).lines(), next_id: 0, person, initialized: Value::Null };
        let initialize = json!({ "protocolVersion": "2025-06-18", "capabilities": capabilities });
        server.initialized = server.request("initialize", initialize).await["result"].clone();
        server
    }

    pub async fn write(&mut self, message: Value) {
        self.input.write_all(format!("{message}\n").as_bytes()).await.unwrap();
    }

    /// Sends a call without waiting for its answer, and returns its id.
    pub async fn start_call(&mut self, name: &str, arguments: Value) -> u64 {
        self.next_id += 1;
        let params = json!({ "name": name, "arguments": arguments });
        self.write(json!({ "jsonrpc": "2.0", "id": self.next_id, "method": "tools/call", "params": params })).await;
        self.next_id
    }

    pub async fn cancel(&mut self, id: u64) {
        let params = json!({ "requestId": id });
        self.write(json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": params })).await;
    }

    /// The next message the server writes.
    pub async fn receive(&mut self) -> Value {
        let line = self.output.next_line().await.unwrap().expect("the server is writing");
        serde_json::from_str(&line).unwrap()
    }

    pub async fn ping(&mut self) -> Value {
        self.next_id += 1;
        self.write(json!({ "jsonrpc": "2.0", "id": self.next_id, "method": "ping" })).await;
        self.receive().await
    }

    pub async fn request(&mut self, method: &str, params: Value) -> Value {
        self.next_id += 1;
        let message = json!({ "jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params });
        self.write(message).await;
        let answered = tokio::time::timeout(std::time::Duration::from_secs(30), async {
            loop {
                let line = self.output.next_line().await.unwrap().expect("the server is writing");
                let reply: Value = serde_json::from_str(&line).unwrap();
                if reply["method"] == "elicitation/create" {
                    let person = self.person.as_mut().expect("only an eliciting client is asked");
                    let result = person(&reply["params"]);
                    let answer = json!({ "jsonrpc": "2.0", "id": reply["id"], "result": result });
                    self.input.write_all(format!("{answer}\n").as_bytes()).await.unwrap();
                } else if reply["id"] == self.next_id {
                    return reply;
                }
            }
        });
        answered.await.unwrap_or_else(|_| panic!("no answer to {method}; a panic above says why"))
    }

    /// Calls a tool. A successful answer must match the tool's published output schema.
    pub async fn call(&mut self, name: &str, arguments: Value) -> Outcome {
        let reply = self.request("tools/call", json!({ "name": name, "arguments": arguments })).await;
        let outcome = Outcome { result: reply["result"].clone() };
        assert!(!outcome.result.is_null(), "{name}: {reply}");
        if !outcome.is_error()
            && let Some(expected) = tool(name).output_schema
        {
            let violations = schema::violations(&outcome.result["structuredContent"], &expected);
            assert!(violations.is_empty(), "{name} output violates its schema: {violations:?}");
        }
        outcome
    }
}

/// The published definition of a tool.
pub fn tool(name: &str) -> trail_mcp::Tool {
    catalog::current().into_iter().find(|tool| tool.name == name).unwrap_or_else(|| panic!("no tool {name}"))
}

/// The metadata of an answer of the daemon.
pub fn metadata() -> Value {
    json!({ "protocolVersion": { "major": 0, "minor": 5 }, "correlationId": "correlation" })
}

/// A model read from its wire form.
pub fn model<T: serde::de::DeserializeOwned>(value: Value) -> T {
    let text = value.to_string();
    serde_json::from_value(value).unwrap_or_else(|error| panic!("{error}: {text}"))
}

/// One element of a scripted observation stream.
#[derive(Debug, Clone)]
pub enum Element {
    /// A value in its wire form, at a revision.
    Value(Value, u64),
    /// A reading the daemon could not take.
    Unavailable(TrailClientError, u64),
    Stale,
    Current,
    Fail(TrailClientError),
}

type Observe = Box<dyn Fn(&str) -> Observation + Send + Sync>;

/// What one subscription yields; `keep_open` stays connected after the last element.
#[derive(Debug, Clone, Default)]
pub struct Observation {
    pub elements: Vec<Element>,
    pub keep_open: bool,
}

impl Observation {
    pub fn of(elements: impl IntoIterator<Item = Element>) -> Self {
        Self { elements: elements.into_iter().collect(), keep_open: false }
    }
}

fn or_dash(value: Option<impl ToString>) -> String {
    value.map_or_else(|| "-".to_owned(), |value| value.to_string())
}

/// The wire word of a unit variant.
fn word(value: &impl serde::Serialize) -> String {
    serde_json::to_value(value).unwrap().as_str().unwrap().to_owned()
}

fn lost() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "lost")
}

/// A reading of the screen gate: `{"unavailable": message}` or the value's wire form.
fn gate_reading<V: serde::de::DeserializeOwned>(value: &Value) -> TrailObservedReading<V> {
    match value.get("unavailable").and_then(Value::as_str) {
        Some(message) => {
            TrailObservedReading::Unavailable(TrailClientError::new(TrailClientErrorCode::DeviceNotReady, message))
        }
        None => TrailObservedReading::Available(model(value.clone())),
    }
}

impl FakeDaemon {
    fn observation(&self, label: String) -> Observation {
        self.record(Invocation::Observe(label.clone()));
        let script = self.handlers.observe.as_ref();
        script.map_or_else(
            || {
                Observation::of([Element::Fail(TrailClientError::new(
                    TrailClientErrorCode::Internal,
                    "The test scripted no answer.",
                ))])
            },
            |script| script(&label),
        )
    }

    fn stream<V: Send + 'static>(
        &self,
        label: String,
        element: impl Fn(Element) -> TrailClientResult<TrailObserved<V>> + Send + 'static,
    ) -> Observations<V> {
        let Observation { elements, keep_open } = self.observation(label);
        let elements = futures_util::stream::iter(elements.into_iter().map(element));
        if keep_open { elements.chain(futures_util::stream::pending()).boxed() } else { elements.boxed() }
    }

    fn observed<V: Send + 'static>(
        &self,
        label: String,
        decode: impl Fn(Value) -> V + Send + 'static,
    ) -> Observations<V> {
        self.stream(label, move |element| match element {
            Element::Value(value, revision) => Ok(TrailObserved::Value { value: decode(value), revision }),
            Element::Unavailable(..) => panic!("only a reading can be unavailable"),
            Element::Stale => Ok(TrailObserved::Stale(lost())),
            Element::Current => Ok(TrailObserved::Current),
            Element::Fail(error) => Err(error),
        })
    }

    fn readings<V: serde::de::DeserializeOwned + Send + 'static>(
        &self,
        label: String,
    ) -> Observations<TrailObservedReading<V>> {
        self.stream(label, |element| match element {
            Element::Value(value, revision) => {
                Ok(TrailObserved::Value { value: TrailObservedReading::Available(model(value)), revision })
            }
            Element::Unavailable(error, revision) => {
                Ok(TrailObserved::Value { value: TrailObservedReading::Unavailable(error), revision })
            }
            Element::Stale => Ok(TrailObserved::Stale(lost())),
            Element::Current => Ok(TrailObserved::Current),
            Element::Fail(error) => Err(error),
        })
    }
}
