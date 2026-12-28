//! One toolbox per namespace. Capabilities come from the *opened* generation. Each
//! call borrows the same Session as input, inspection and video, including trip playback.
mod accessibility;
pub mod app_logs;
pub mod camera;
mod environment;
mod inspection;
mod interactions;
pub mod microphone;
pub mod reader;
pub mod traffic;
pub use inspection::{CpuTime, Inspection, ProcessSample};
pub use interactions::simulated_permission;

use crate::{Feature, Instances, connection::Connection, unavailable};
use async_trait::async_trait;
use std::sync::Arc;
use trail_base::{Capabilities, CapabilityRequest, ChangeSignal, DeviceNamespace, TrailResult};
use trail_location::{LocationCoordinates, LocationToolProvider};
use trail_tools::{
    AccessibilitySettingKey, AccessibilitySettingsChangeObserving, AccessibilitySettingsPayload,
    AccessibilitySettingsReadMode, AccessibilityToolProvider, AppPermissionsProviderPayload,
    BiometricEnrollmentChangeObserving, BiometricMatchOutcome, BiometricModality, BiometricPromptProviderPayload,
    BiometricsToolProvider, ClipboardChangeObserving, ClipboardToolProvider, PermissionKind, PermissionStatus,
    PermissionsChangeObserving, PermissionsToolProvider, RegionalChanges, RegionalSettings, RegionalToolProvider,
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolProvider,
    ToolSessionContext,
};

#[derive(Clone, Copy)]
pub enum PermissionChange {
    Set(PermissionKind, PermissionStatus),
    Reset,
}

/// A service can be offered only if both the protocol and this launch enable it.
/// The default implementations refuse before any engine side effect.
#[async_trait]
pub trait Simulation: Send + Sync {
    fn camera_sources(&self) -> &'static [trail_tools::CameraSourceKind] {
        &[]
    }
    async fn camera(&self, _action: camera::Action<'_>) -> TrailResult<camera::Observation> {
        Err(unavailable("get_camera"))
    }
    async fn microphone(&self) -> TrailResult<microphone::Activity> {
        Err(unavailable("get_microphone"))
    }
    async fn read_clipboard(&self) -> TrailResult<String> {
        Err(unavailable("get_clipboard"))
    }
    async fn write_clipboard(&self, _text: &str) -> TrailResult<()> {
        Err(unavailable("set_clipboard"))
    }
    async fn location(&self, _coordinates: Option<LocationCoordinates>) -> TrailResult<()> {
        Err(unavailable("set_location"))
    }
    async fn permissions(&self, _change: Option<PermissionChange>) -> TrailResult<AppPermissionsProviderPayload> {
        Err(unavailable("list_permissions"))
    }
    async fn settings(&self, _mode: AccessibilitySettingsReadMode) -> TrailResult<AccessibilitySettingsPayload> {
        Err(unavailable("get_accessibility_settings"))
    }
    async fn change_setting(&self, _key: AccessibilitySettingKey, _value: &str) -> TrailResult<()> {
        Err(unavailable("set_accessibility_settings"))
    }
    async fn regional(&self) -> TrailResult<RegionalSettings> {
        Err(unavailable("get_regional_settings"))
    }
    async fn change_regional(&self, _changes: &RegionalChanges, _current: &RegionalSettings) -> TrailResult<()> {
        Err(unavailable("set_regional_settings"))
    }
    async fn biometric_prompt(&self) -> TrailResult<BiometricPromptProviderPayload> {
        Err(unavailable("get_biometrics"))
    }
    fn biometric_sensor(&self) -> Option<BiometricModality> {
        None
    }
    async fn enrollment(&self, _enrolled: Option<bool>) -> TrailResult<bool> {
        Err(unavailable("get_biometrics"))
    }
    async fn biometric_answer(&self, _result: BiometricMatchOutcome) -> TrailResult<()> {
        Err(unavailable("respond_biometric_prompt"))
    }
}

/// The signals follow the lifetime of this app, including between short Session leases.
#[derive(Default)]
pub struct SimulationEvents {
    pub(super) background: std::sync::atomic::AtomicBool,
    pub(super) application: ChangeSignal<()>,
    pub(super) screen: ChangeSignal<()>,
    pub(super) fold: ChangeSignal<()>,
    pub(super) relaunched: ChangeSignal<()>,
    reader: ChangeSignal<()>,
    clipboard: ChangeSignal<()>,
    app_data: ChangeSignal<()>,
    pub(super) permissions: ChangeSignal<()>,
    pub(super) microphone: microphone::Updates,
    pub(super) accessibility: ChangeSignal<()>,
    pub(super) regional: ChangeSignal<()>,
    pub(super) location: ChangeSignal<()>,
    biometrics: ChangeSignal<()>,
}

impl SimulationEvents {
    pub(super) fn activity(&self, background: bool) {
        if self.background.swap(background, std::sync::atomic::Ordering::AcqRel) != background {
            self.application.notify_all();
        }
        self.input();
    }

    pub(super) fn did_relaunch(&self) {
        self.microphone.reset();
        self.relaunched.notify_all();
        self.fold.notify_all();
        self.activity(false);
    }

    pub(crate) fn input(&self) {
        self.screen.notify_all();
        self.reader.notify_all();
        self.clipboard.notify_all();
        self.app_data.notify_all();
        self.permissions.notify_all();
        self.microphone.signal.notify_all();
    }
}

struct Provider {
    namespace: DeviceNamespace,
    instances: Arc<Instances>,
}

impl Instances {
    pub fn tool_providers(self: &Arc<Self>) -> Vec<Arc<dyn ToolProvider>> {
        self.engines
            .iter()
            .map(|engine| {
                Arc::new(Provider { namespace: engine.namespace(), instances: self.clone() }) as Arc<dyn ToolProvider>
            })
            .collect()
    }
}

impl Connection {
    fn service(&self, feature: Feature) -> TrailResult<&dyn Simulation> {
        self.require_feature(feature)?;
        self.control.simulation().ok_or_else(|| unavailable(feature.operations()[0]))
    }

    fn service_for(&self, features: &[Feature]) -> TrailResult<&dyn Simulation> {
        let feature = features
            .iter()
            .find(|&&candidate| self.control.supports(candidate))
            .ok_or_else(|| unavailable(features[0].operations()[0]))?;
        self.service(*feature)
    }
}

impl Provider {
    async fn with<T, F, Fut>(&self, context: &ToolSessionContext, body: F) -> TrailResult<T>
    where
        F: FnOnce(Arc<Connection>) -> Fut + Send,
        Fut: Future<Output = TrailResult<T>> + Send,
        T: Send,
    {
        if context.device_id().namespace() != self.namespace {
            return Err(unavailable("instance_namespace"));
        }
        context
            .access
            .with_platform_connection(|connection: Arc<Connection>| async move {
                connection.ready()?;
                body(connection).await
            })
            .await
    }
}

impl Capabilities for Provider {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        self.offer_inspection(request);
        request.offer::<dyn trail_tools::CameraToolProvider>(|| self.clone());
        request.offer::<dyn trail_tools::ScreenReaderToolProvider>(|| self.clone());
        request.offer::<dyn trail_tools::ScreenReaderSpeechChangeObserving>(|| self.clone());
        request.offer::<dyn AccessibilityToolProvider>(|| self.clone());
        request.offer::<dyn AccessibilitySettingsChangeObserving>(|| self.clone());
        request.offer::<dyn ClipboardToolProvider>(|| self.clone());
        request.offer::<dyn ClipboardChangeObserving>(|| self.clone());
        request.offer::<dyn LocationToolProvider>(|| self.clone());
        request.offer::<dyn PermissionsToolProvider>(|| self.clone());
        request.offer::<dyn PermissionsChangeObserving>(|| self.clone());
        request.offer::<dyn RegionalToolProvider>(|| self.clone());
        request.offer::<dyn BiometricsToolProvider>(|| self.clone());
        request.offer::<dyn BiometricEnrollmentChangeObserving>(|| self.clone());
    }
}

#[async_trait]
impl ToolProvider for Provider {
    fn provider_id(&self) -> &str {
        if self.namespace == DeviceNamespace::IosInstance { "ios-instance" } else { "android-instance" }
    }
    fn namespace(&self) -> DeviceNamespace {
        self.namespace
    }
    async fn capabilities(&self, context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        self.with(context, |connection| async move { Ok(catalog(&connection.control.features())) }).await
    }
}

const SETTINGS: &[Feature] = &[Feature::Appearance, Feature::TextSize, Feature::Display, Feature::Signals];
const REGIONAL: &[Feature] = &[Feature::Regional, Feature::Clock];

fn catalog(features: &[Feature]) -> Vec<ToolCapabilityAvailability> {
    use ToolCapabilityId as Id;
    let mut report = Vec::new();
    let mut offer = |id, operations: &[&str]| {
        let ready = ToolCapabilityStatus::Ready;
        let operations = operations.iter().map(|op| ToolOperationAvailability::new(*op, ready, None)).collect();
        report.push(ToolCapabilityAvailability::new(id, ready, operations, None));
    };
    let mut accessibility = vec!["tree"];
    if features.contains(&Feature::HitTest) {
        accessibility.push("hitTest");
    }
    if SETTINGS.iter().any(|f| features.contains(f)) {
        accessibility.extend(["settings.read", "settings.restore", "settings.set"]);
    }
    offer(Id::Accessibility, &accessibility);
    if features.contains(&Feature::Microphone) {
        offer(Id::Microphone, &["get"]);
    }
    if features.contains(&Feature::Camera) {
        let mut operations = vec!["describe", "health", "set"];
        if features.contains(&Feature::CameraClear) {
            operations.push("clear");
        }
        if features.contains(&Feature::CameraQr) {
            operations.push("set.qr");
        }
        offer(Id::Camera, &operations);
    }
    if features.contains(&Feature::Reader) {
        use trail_tools::ScreenReaderOperation as Op;
        let mut operations = vec![
            Op::STATE,
            Op::ENABLE,
            Op::DISABLE,
            Op::CURSOR_READ,
            Op::SPEECH_READ,
            Op::SPEECH_STREAM,
            "command.first",
            "command.last",
            "command.next",
            "command.previous",
        ];
        if features.contains(&Feature::ReaderMove) {
            operations.push(Op::CURSOR_MOVE);
        }
        if features.contains(&Feature::ReaderActivation) {
            operations.push("command.activate");
        }
        if features.contains(&Feature::Announcements) {
            operations.push(Op::ANNOUNCEMENTS_READ);
        }
        offer(Id::ScreenReader, &operations);
    }
    if features.contains(&Feature::Network) {
        let mut operations = vec!["traffic.start", "traffic.stop", "traffic.events"];
        if features.contains(&Feature::AppConnectivity) {
            operations.extend(["condition.status", "condition.offline", "condition.clear", "condition.reconcile"]);
        }
        offer(Id::Network, &operations);
    }
    if features.contains(&Feature::Logs) {
        let mut operations = vec!["backfill", "follow"];
        if features.contains(&Feature::Metro) {
            operations.extend(["javascript.backfill", "javascript.follow"]);
        }
        offer(Id::Logs, &operations);
    }
    if features.contains(&Feature::Performance) {
        offer(Id::Performance, &["sample"]);
    }
    if features.contains(&Feature::AppData) {
        offer(Id::AppData, &["listSources", "readContent", "readTable"]);
    }
    if features.contains(&Feature::Location) {
        offer(Id::Location, &["clear", "current", "set"]);
    }
    if features.contains(&Feature::Clipboard) {
        offer(Id::Clipboard, &["read", "write"]);
    }
    if features.contains(&Feature::Permissions) {
        if features.contains(&Feature::ResetPermissions) {
            offer(Id::Permissions, &["list", "reset", "set"]);
        } else {
            offer(Id::Permissions, &["list", "set"]);
        }
    }
    if REGIONAL.iter().any(|f| features.contains(f)) {
        offer(Id::Regional, &["get", "set"]);
    }
    if features.contains(&Feature::Biometrics) {
        offer(Id::Biometrics, &["detect-prompt", "get-enrollment", "match", "non-match", "set-enrollment"]);
    }
    report
}
