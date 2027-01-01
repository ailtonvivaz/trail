//! A daemon over a fake device, asked one operation at a time.

use std::collections::HashMap;
use std::sync::Arc;

use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace, TrailError};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_operations::{
    OperationBody, OperationFailure, OperationReply, OperationRequest, OperationResult, OperationServices,
    OperationTable,
};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::DaemonCrashEvidenceProvider;
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, HostDiskSpace, PlatformSetupProvider};
use trail_runtime::{
    DevicePhysicalOrientation, InputResolution, InputResolutionMethod, NormalizedPoint, PerceptionRole,
    PlatformActionResult, PlatformPerceptionNode, PlatformPerceptionObservation, PlatformScreenshot, ScreenGeometry,
    ScreenPixelSize, ScreenRect, SessionLifecycleState,
};
use trail_session::testing::{
    FakeFoldFixture, FakeIdGenerator, FakeInputFixture, FakeOutputFixture, FakeScreenVideoDevice, FakeSessionAdapter,
    FakeSessionStage,
};
use trail_tools::ToolProvider;

pub const DEVICE: &str = "ios-simulator:daemon-operations-device";
pub const APPLICATION: &str = "com.example.app";
pub const ACTION: &str = "11111111-2222-4333-8444-555555555555";
pub const CORRELATION: &str = "corr-operations";

pub struct Daemon {
    pub adapter: Arc<FakeSessionAdapter>,
    pub application: Arc<DaemonApplication>,
    pub table: OperationTable,
    _directory: tempfile::TempDir,
}

pub fn screen() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(10.0, 20.0, 100.0, 200.0).unwrap(),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap()
}

pub fn png() -> Vec<u8> {
    png_of(200, 400)
}

/// The start of a PNG that declares this size.
pub fn png_of(width: u32, height: u32) -> Vec<u8> {
    let mut png = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13];
    png.extend(b"IHDR");
    png.extend(width.to_be_bytes());
    png.extend(height.to_be_bytes());
    png
}

/// An application whose only control is a button labelled `label`.
pub fn observation(label: &str) -> PlatformPerceptionObservation {
    let geometry = screen();
    let root = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        geometry.viewport_in_screen_points,
        true,
    );
    let mut button = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::Button,
        "Button",
        ScreenRect::new(20.0, 40.0, 80.0, 44.0).unwrap(),
        true,
    );
    button.accessibility_identifier = Some("continue".to_owned());
    button.label = Some(label.to_owned());
    button.focused = Some(false);
    button.selected = Some(false);
    PlatformPerceptionObservation::new(APPLICATION, geometry, vec![root, button])
}

pub fn tapped() -> PlatformActionResult {
    let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
    resolution.point = Some(NormalizedPoint::new(0.25, 0.75).unwrap());
    resolution.geometry = Some(screen());
    PlatformActionResult {
        resolution: Some(resolution),
        resolution_nanoseconds: 20,
        dispatch_nanoseconds: 30,
        touches: Vec::new(),
    }
}

impl Daemon {
    pub fn new() -> Self {
        Self::with_input(FakeInputFixture::with_result(tapped()))
    }

    pub fn with_input(input: FakeInputFixture) -> Self {
        Self::with(Some(input), None, Vec::new(), Vec::new())
    }

    /// A device whose Session answers through `tools`.
    pub fn with_tools(tools: Arc<dyn ToolProvider>) -> Self {
        Self::with(None, None, vec![tools], Vec::new())
    }

    /// A device whose Session takes no input.
    pub fn without_input() -> Self {
        Self::with(None, None, Vec::new(), Vec::new())
    }

    pub fn with_fold(fold: Arc<FakeFoldFixture>) -> Self {
        Self::with(None, Some(fold), Vec::new(), Vec::new())
    }

    /// A daemon that collects crashes from `providers`.
    pub fn with_crash_providers(providers: Vec<DaemonCrashEvidenceProvider>) -> Self {
        Self::with(Some(FakeInputFixture::with_result(tapped())), None, Vec::new(), providers)
    }

    /// A daemon that sets platforms up through `provider`, on a disk with 100 GB free.
    pub fn with_platform_setup(provider: Arc<dyn PlatformSetupProvider>) -> Self {
        Self::with_platform_providers(vec![provider])
    }

    pub fn with_platform_providers(providers: Vec<Arc<dyn PlatformSetupProvider>>) -> Self {
        Self::build(None, None, Vec::new(), Vec::new(), None, |configuration| {
            configuration.platform_setup_providers = providers;
            configuration.platform_setup_disk_space =
                Arc::new(|| Some(HostDiskSpace { free_bytes: 100_000_000_000, volume: "/".to_owned() }));
        })
    }

    pub fn with_video() -> Self {
        Self::build(None, None, Vec::new(), Vec::new(), Some(Arc::new(FakeScreenVideoDevice::new(false))), |_| {})
    }

    fn with(
        input: Option<FakeInputFixture>,
        fold: Option<Arc<FakeFoldFixture>>,
        tools: Vec<Arc<dyn ToolProvider>>,
        crash_evidence_providers: Vec<DaemonCrashEvidenceProvider>,
    ) -> Self {
        Self::build(input, fold, tools, crash_evidence_providers, None, |_| {})
    }

    fn build(
        input: Option<FakeInputFixture>,
        fold: Option<Arc<FakeFoldFixture>>,
        tools: Vec<Arc<dyn ToolProvider>>,
        crash_evidence_providers: Vec<DaemonCrashEvidenceProvider>,
        video: Option<Arc<FakeScreenVideoDevice>>,
        adjust: impl FnOnce(&mut DaemonApplicationConfiguration),
    ) -> Self {
        let device_id = DeviceId::parse(DEVICE).unwrap();
        let mut device = DeviceDescriptorInit::new(device_id, "iPhone", "iOS Test", DeviceObservedState::Started, 100);
        device.boot_identity = Some("daemon-operations-boot".to_owned());
        let mut output = FakeOutputFixture::new(
            screen(),
            PlatformScreenshot::new(png(), screen(), "a".repeat(64)).unwrap(),
            HashMap::from([(APPLICATION.to_owned(), observation("Continue"))]),
        );
        output.screen_video = video;
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-ios-simulator",
            DeviceNamespace::IosSimulator,
            vec![DeviceDescriptor::new(device).unwrap()],
            Some(output),
            input,
            fold,
        ));
        Self::with_adapter(adapter, tools, crash_evidence_providers, adjust)
    }

    pub fn with_iphone(id: &str) -> Self {
        use trail_device::{DeviceTransport, PhysicalDeviceConnection};
        let mut device = DeviceDescriptorInit::new(
            DeviceId::parse(id).unwrap(),
            "Test iPhone",
            "iOS 27",
            DeviceObservedState::Started,
            100,
        );
        device.boot_identity = Some("boot-phone".into());
        device.physical_connection = Some(
            PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None)
                .unwrap(),
        );
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-ios-device",
            DeviceNamespace::IosDevice,
            vec![DeviceDescriptor::new(device).unwrap()],
            None,
            None,
            None,
        ));
        Self::with_adapter(adapter, Vec::new(), Vec::new(), |_| {})
    }

    fn with_adapter(
        adapter: Arc<FakeSessionAdapter>,
        tools: Vec<Arc<dyn ToolProvider>>,
        crash_evidence_providers: Vec<DaemonCrashEvidenceProvider>,
        adjust: impl FnOnce(&mut DaemonApplicationConfiguration),
    ) -> Self {
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-operations", vec![adapter.clone()]);
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        configuration.tool_providers = tools;
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let directory = tempfile::tempdir().unwrap();
        let mut configuration =
            DaemonApplicationConfiguration::new(runtime, directory.path().join("data"), directory.path().join("cache"));
        configuration.crash_evidence_providers = crash_evidence_providers;
        adjust(&mut configuration);
        let application = DaemonApplication::new(configuration);
        let table = OperationTable::new(OperationServices { application: application.clone(), remote_access: None });
        Self { adapter, application, table, _directory: directory }
    }

    pub async fn serve(&self, operation_id: &str, body: &Value) -> OperationResult {
        self.serve_bytes(operation_id, body.to_string().into_bytes()).await
    }

    pub async fn serve_bytes(&self, operation_id: &str, body: Vec<u8>) -> OperationResult {
        self.serve_from(operation_id, body, false).await
    }

    /// As [`Daemon::serve`], asked by a paired device over remote access.
    pub async fn serve_remote(&self, operation_id: &str, body: &Value) -> OperationResult {
        self.serve_from(operation_id, body.to_string().into_bytes(), true).await
    }

    async fn serve_from(&self, operation_id: &str, body: Vec<u8>, through_remote: bool) -> OperationResult {
        self.serve_request(operation_id, HashMap::new(), HashMap::new(), body, through_remote).await
    }

    /// A request that names things in its path and query and has no body.
    pub async fn addressed(
        &self,
        operation_id: &str,
        path: &[(&str, &str)],
        query: &[(&str, &str)],
    ) -> OperationResult {
        let items = |pairs: &[(&str, &str)]| {
            pairs.iter().map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect()
        };
        self.serve_request(operation_id, items(path), items(query), Vec::new(), false).await
    }

    async fn serve_request(
        &self,
        operation_id: &str,
        path: HashMap<String, String>,
        query: HashMap<String, String>,
        body: Vec<u8>,
        through_remote: bool,
    ) -> OperationResult {
        let request = OperationRequest {
            path,
            query,
            body,
            correlation_id: CORRELATION.to_owned(),
            protocol_version: ProtocolVersion::CURRENT,
            client_name: Some("Ada".to_owned()),
            through_remote,
        };
        self.table.serve(operation_id, request).expect("the daemon serves this operation").await
    }

    /// The JSON body of a 200.
    pub async fn json(&self, operation_id: &str, body: &Value) -> Value {
        match self.serve(operation_id, body).await.unwrap() {
            OperationReply { status: 200, body: OperationBody::Json(body), .. } => body,
            other => panic!("expected a JSON body, got {other:?}"),
        }
    }

    pub async fn refusal(&self, operation_id: &str, body: &Value) -> TrailError {
        match self.serve(operation_id, body).await {
            Err(OperationFailure::Trail(error)) => error,
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    pub fn count(&self, stage: FakeSessionStage) -> usize {
        self.adapter.recorded_events().iter().filter(|event| event.stage == stage).count()
    }

    /// The Session is ready and nobody holds it.
    pub fn assert_idle(&self) {
        let sessions = self.application.session_snapshots().unwrap();
        assert_eq!(sessions[0].state, SessionLifecycleState::Ready);
        assert_eq!(sessions[0].refcount, 0);
        assert_eq!(sessions[0].owners, []);
        assert_eq!(sessions[0].claims, []);
        assert_eq!(sessions[0].last_failure, None);
    }
}

pub fn client(extra: Value) -> Value {
    let mut body = json!({ "deviceId": DEVICE, "clientKind": "test", "clientInstanceId": "daemon-operations-tests" });
    body.as_object_mut().unwrap().extend(extra.as_object().cloned().unwrap_or_default());
    body
}
