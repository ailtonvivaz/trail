use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_android::{
    AndroidScreenshotCapturer, AndroidScreenshotCommand, AndroidScreenshotCommandExecuting,
    AndroidScreenshotCommandExecutionError, AndroidScreenshotCommandResult, AndroidScreenshotCommandTermination,
};
use trail_android_runner::{
    AndroidRunnerAccessibilityHitTest, AndroidRunnerAccessibilityNode, AndroidRunnerAccessibilitySnapshot,
    AndroidRunnerAccessibilityToolsConnection, AndroidRunnerClipboardToolsConnection, AndroidRunnerOutputConnection,
    AndroidRunnerRecoverableConnection, AndroidRunnerSessionCapabilityConnection,
};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Capabilities, CapabilityRequest, ContinuousRuntimeClock, DeviceId, DeviceNamespace, SharedClock, TrailError,
    TrailErrorCode, TrailResult,
};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, InputConnection, NormalizedPoint,
    PerceptionOutputConnection, PerceptionRequest, PerceptionRole, PhysicalInputAction, PlatformActionResult,
    PlatformInputAction, PlatformInputActionRequest, PlatformPerceptionNode, PlatformPerceptionObservation,
    ScreenGeometry, ScreenOutputConnection, ScreenPixelSize, ScreenRect, SessionClientKind, SessionOwnerRequest,
    SessionReadiness, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter};

use crate::test_support::{NoRunnerProcessExecutor, session_cleanup};
use crate::{AndroidEmulatorSessionConnection, AndroidEmulatorSessionConnectionParts};

fn geometry(width: i64, height: i64) -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width as f64, height as f64).unwrap(),
        Some(ScreenPixelSize::new(width, height).unwrap()),
        1.0,
        None,
        None,
        None,
    )
    .unwrap()
}

fn device_descriptor() -> DeviceDescriptor {
    let mut init = DeviceDescriptorInit::new(
        DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap(),
        "Pixel API 36",
        "Android 16",
        DeviceObservedState::Started,
        1,
    );
    init.boot_identity = Some("12345678-1234-4234-8234-123456789abc".to_owned());
    init.session_readiness = SessionReadiness::Ready;
    DeviceDescriptor::new(init).unwrap()
}

fn png(width: u32, height: u32) -> Vec<u8> {
    let mut png = vec![137, 80, 78, 71, 13, 10, 26, 10];
    png.extend_from_slice(&[0, 0, 0, 13]);
    png.extend_from_slice(b"IHDR");
    png.extend_from_slice(&width.to_be_bytes());
    png.extend_from_slice(&height.to_be_bytes());
    png
}

fn screenshot_result(width: u32, height: u32) -> AndroidScreenshotCommandResult {
    AndroidScreenshotCommandResult::new(AndroidScreenshotCommandTermination::Exited(0), png(width, height), Vec::new())
}

fn make_connection(
    raw: Arc<dyn AndroidRunnerSessionCapabilityConnection>,
    screenshot_capturer: AndroidScreenshotCapturer,
    screenshot_deadline_nanoseconds: u64,
    clock: SharedClock,
) -> Arc<AndroidEmulatorSessionConnection> {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap();
    let mut parts = AndroidEmulatorSessionConnectionParts::new(
        Some(raw),
        session_cleanup(&device_id, Arc::new(NoRunnerProcessExecutor)),
        "adb",
        "emulator-5554",
        screenshot_deadline_nanoseconds,
        Arc::new(NoRunnerProcessExecutor),
        clock,
    );
    parts.screenshot_capturer = Arc::new(screenshot_capturer);
    AndroidEmulatorSessionConnection::new(parts)
}

fn default_connection(raw: Arc<dyn AndroidRunnerSessionCapabilityConnection>) -> Arc<AndroidEmulatorSessionConnection> {
    make_connection(raw, AndroidScreenshotCapturer::new(), 1_000_000_000, ContinuousRuntimeClock::shared())
}

fn fake_clock() -> SharedClock {
    Arc::new(FakeRuntimeClock::new(0))
}

/// Screenshot retries exactly once with fresh Runner geometry after a rotation race.
#[tokio::test]
async fn screenshot_retries_one_rotation_race() {
    let portrait = geometry(2, 3);
    let landscape = geometry(3, 2);
    let raw = OutputRawConnection::new(vec![portrait, landscape]);
    let executor = OutputScreenshotExecutor::new(vec![screenshot_result(3, 2), screenshot_result(3, 2)]);
    let connection = make_connection(
        raw.clone(),
        AndroidScreenshotCapturer::with_executor(executor.clone()),
        30_000_000_000,
        fake_clock(),
    );

    let screenshot = connection.capture_screenshot().await.unwrap();

    assert_eq!(screenshot.geometry, landscape);
    assert_eq!(raw.counts().geometry, 2);
    assert_eq!(executor.command_count(), 2);
    assert_eq!(raw.counts().perception, 0);
}

/// A malformed screenshot never consumes the one rotation retry.
#[tokio::test]
async fn malformed_screenshot_does_not_retry() {
    let raw = OutputRawConnection::new(vec![geometry(2, 3)]);
    let executor = OutputScreenshotExecutor::new(vec![AndroidScreenshotCommandResult::new(
        AndroidScreenshotCommandTermination::Exited(0),
        vec![0x00, 0x01, 0x02],
        Vec::new(),
    )]);
    let connection = make_connection(
        raw.clone(),
        AndroidScreenshotCapturer::with_executor(executor.clone()),
        1_000_000_000,
        fake_clock(),
    );

    let error = connection.capture_screenshot().await.expect_err("Expected the malformed PNG to fail.");
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("reason"), Some("screenshot_png_header_invalid"));

    assert_eq!(raw.counts().geometry, 1);
    assert_eq!(executor.command_count(), 1);
}

/// An unchanged geometry does not disguise a PNG mismatch as rotation.
#[tokio::test]
async fn unchanged_geometry_does_not_retry() {
    let portrait = geometry(2, 3);
    let raw = OutputRawConnection::new(vec![portrait, portrait]);
    let executor = OutputScreenshotExecutor::new(vec![screenshot_result(3, 2)]);
    let connection = make_connection(
        raw.clone(),
        AndroidScreenshotCapturer::with_executor(executor.clone()),
        1_000_000_000,
        fake_clock(),
    );

    let error = connection
        .capture_screenshot()
        .await
        .expect_err("Expected an unchanged geometry mismatch to fail without retry.");
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
    assert_eq!(error.detail_value("reason"), Some("screenshot_pixel_size_mismatch"));

    assert_eq!(raw.counts().geometry, 2);
    assert_eq!(executor.command_count(), 1);
}

/// Screenshot retries consume one total monotonic deadline.
#[tokio::test]
async fn screenshot_uses_one_total_deadline() {
    let clock = Arc::new(FakeRuntimeClock::new(100));
    let raw = OutputRawConnection::new(vec![geometry(2, 3), geometry(3, 2)]);
    let executor = Arc::new(AdvancingOutputScreenshotExecutor {
        results: Mutex::new(vec![screenshot_result(3, 2), screenshot_result(3, 2)]),
        clock: clock.clone(),
        advance_after_first: 4_000_000_000,
        timeouts: Mutex::default(),
    });
    let connection =
        make_connection(raw, AndroidScreenshotCapturer::with_executor(executor.clone()), 10_000_000_000, clock);

    connection.capture_screenshot().await.unwrap();

    assert_eq!(*executor.timeouts.lock().unwrap(), vec![10_000_000_000, 6_000_000_000]);
}

/// Shutdown closes admissions and waits for an in-flight ADB screenshot.
#[tokio::test]
async fn shutdown_waits_for_screenshot() {
    let raw = OutputRawConnection::new(vec![geometry(2, 3)]);
    let executor = Arc::new(BlockingOutputScreenshotExecutor {
        result: screenshot_result(2, 3),
        started: Notify::new(),
        released: Notify::new(),
    });
    let connection =
        make_connection(raw, AndroidScreenshotCapturer::with_executor(executor.clone()), 1_000_000_000, fake_clock());
    let completed = Arc::new(AtomicBool::new(false));

    let screenshot_task = tokio::spawn({
        let connection = connection.clone();
        async move { connection.capture_screenshot().await }
    });
    executor.started.notified().await;
    let shutdown_task = tokio::spawn({
        let (connection, completed) = (connection.clone(), completed.clone());
        async move {
            let report = connection.shutdown().await;
            completed.store(true, Ordering::SeqCst);
            report
        }
    });
    while !connection.has_begun_shutdown_for_testing() {
        tokio::task::yield_now().await;
    }

    assert!(!completed.load(Ordering::SeqCst));
    let error = connection.ping().await.expect_err("Expected shutdown to reject a new operation admission.");
    assert_eq!(error.code, TrailErrorCode::RunnerUnavailable);

    executor.released.notify_one();
    screenshot_task.await.unwrap().unwrap();
    let report = shutdown_task.await.unwrap();
    assert!(report.resource_absence_proven);
    assert!(completed.load(Ordering::SeqCst));
}

/// Shutdown closes admissions and waits for an in-flight input mutation.
#[tokio::test]
async fn shutdown_waits_for_input() {
    let raw = OutputRawConnection::blocking_input(vec![geometry(2, 3)]);
    let connection = default_connection(raw.clone());
    let completed = Arc::new(AtomicBool::new(false));
    let request = PlatformInputActionRequest {
        action_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa".to_owned(),
        action: PlatformInputAction::Physical(PhysicalInputAction::Home),
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: None,
    };

    let input_task = tokio::spawn({
        let (connection, request) = (connection.clone(), request.clone());
        async move { connection.perform_input(request).await }
    });
    raw.input_started.notified().await;
    let shutdown_task = tokio::spawn({
        let (connection, completed) = (connection.clone(), completed.clone());
        async move {
            let report = connection.shutdown().await;
            completed.store(true, Ordering::SeqCst);
            report
        }
    });
    while !connection.has_begun_shutdown_for_testing() {
        tokio::task::yield_now().await;
    }

    assert!(!completed.load(Ordering::SeqCst));
    let error =
        connection.perform_input(request).await.expect_err("Expected shutdown to reject a new Input admission.");
    assert_eq!(error.code, TrailErrorCode::RunnerUnavailable);

    raw.input_released.notify_one();
    input_task.await.unwrap().unwrap();
    let report = shutdown_task.await.unwrap();
    assert!(report.resource_absence_proven);
    assert!(completed.load(Ordering::SeqCst));
}

/// Semantic Perception errors preserve the warm Runner connection.
#[tokio::test]
async fn semantic_perception_error_preserves_warm_connection() {
    let raw = OutputRawConnection::failing_perception(
        vec![geometry(2, 3)],
        TrailError::new(TrailErrorCode::ApplicationNotForeground, "The requested application is not foreground.")
            .retryable(true),
    );
    let connection = default_connection(raw.clone());
    let request = PerceptionRequest::new("com.example.app").unwrap();

    let error = connection.capture_perception(&request).await.expect_err("Expected the semantic Runner rejection.");
    assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);

    connection.ping().await.unwrap();
    assert_eq!(raw.counts().perception, 1);
    assert_eq!(raw.counts().ping, 1);
    assert_eq!(raw.counts().shutdown, 0);
}

/// Structural Perception errors are relayed without a semantic retry.
#[tokio::test]
async fn structural_perception_error_is_relayed() {
    let raw = OutputRawConnection::failing_perception(
        vec![geometry(2, 3)],
        TrailError::new(TrailErrorCode::ProtocolMismatch, "The Runner response is malformed."),
    );
    let connection = default_connection(raw.clone());
    let request = PerceptionRequest::new("com.example.app").unwrap();

    let error = connection.capture_perception(&request).await.expect_err("Expected the structural Runner failure.");
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);

    assert_eq!(raw.counts().perception, 1);
}

/// Session wrapper publishes Runner Accessibility and Clipboard nominal capabilities.
#[tokio::test]
async fn wrapper_publishes_runner_tool_capabilities() {
    let raw = OutputRawConnection::new(vec![geometry(2, 3)]);
    let connection = default_connection(raw);
    let device = device_descriptor();
    let device_id = device.device_id.clone();
    let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new(
        "daemon-output-tools",
        vec![Arc::new(OutputWrapperAdapter { device, connection })],
    ))
    .unwrap();
    let owner = SessionOwnerRequest::new(
        SessionClientKind::Test,
        "android-output-tools",
        "tools.wrapper",
        "android-output-tools-correlation",
        None,
    )
    .unwrap();
    let handle = runtime.open_session(&device_id, &owner).await.unwrap();
    let access = handle.access();
    let tree = access
        .with_platform_connection::<dyn AndroidRunnerAccessibilityToolsConnection, _, _, _>(
            |accessibility| async move { accessibility.capture_accessibility_tree(3000, 60).await },
        )
        .await
        .unwrap();
    let hit = access
        .with_platform_connection::<dyn AndroidRunnerAccessibilityToolsConnection, _, _, _>(
            |accessibility| async move {
                accessibility.hit_test_accessibility(NormalizedPoint::new(0.5, 0.5)?, 3000, 60).await
            },
        )
        .await
        .unwrap();
    let text = access
        .with_platform_connection::<dyn AndroidRunnerClipboardToolsConnection, _, _, _>(|clipboard| async move {
            clipboard.read_clipboard().await
        })
        .await
        .unwrap();
    let byte_count = access
        .with_platform_connection::<dyn AndroidRunnerClipboardToolsConnection, _, _, _>(|clipboard| async move {
            clipboard.write_clipboard("novo".to_owned()).await
        })
        .await
        .unwrap();
    handle.close();

    assert_eq!(tree.nodes.len(), 1);
    assert_eq!(hit.node.map(|node| node.index), Some(0));
    assert_eq!(text, "clipboard");
    assert_eq!(byte_count, 4);
    let shutdown = runtime.shutdown().await;
    assert!(shutdown.cleanup_failures.is_empty());
}

/// Session wrapper reports absent inner Runner tool protocols as unsupported.
#[tokio::test]
async fn wrapper_does_not_invent_runner_tool_capabilities() {
    let raw = OutputRawConnection::new(vec![geometry(2, 3)]);
    let connection = default_connection(Arc::new(OutputRawConnectionWithoutRunnerTools { base: raw }));

    assert!(!connection.supports_accessibility_tools().await.unwrap());
    assert!(!connection.supports_clipboard_tools().await.unwrap());
    assert!(!connection.supports_clipboard_write().await.unwrap());
}

struct OutputWrapperAdapter {
    device: DeviceDescriptor,
    connection: Arc<AndroidEmulatorSessionConnection>,
}

impl Capabilities for OutputWrapperAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for OutputWrapperAdapter {
    fn adapter_id(&self) -> String {
        "android-output-tools-wrapper".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for OutputWrapperAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Output test device not found."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(self.connection.clone())
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

#[derive(Debug, Default, Clone, Copy)]
struct OutputCounts {
    geometry: usize,
    perception: usize,
    ping: usize,
    shutdown: usize,
}

struct OutputRawConnection {
    geometries: Mutex<Vec<ScreenGeometry>>,
    perception_error: Option<TrailError>,
    block_input: bool,
    counts: Mutex<OutputCounts>,
    input_started: Notify,
    input_released: Notify,
}

impl OutputRawConnection {
    fn with(geometries: Vec<ScreenGeometry>, perception_error: Option<TrailError>, block_input: bool) -> Arc<Self> {
        Arc::new(Self {
            geometries: Mutex::new(geometries),
            perception_error,
            block_input,
            counts: Mutex::default(),
            input_started: Notify::new(),
            input_released: Notify::new(),
        })
    }

    fn new(geometries: Vec<ScreenGeometry>) -> Arc<Self> {
        Self::with(geometries, None, false)
    }

    fn failing_perception(geometries: Vec<ScreenGeometry>, error: TrailError) -> Arc<Self> {
        Self::with(geometries, Some(error), false)
    }

    fn blocking_input(geometries: Vec<ScreenGeometry>) -> Arc<Self> {
        Self::with(geometries, None, true)
    }

    fn counts(&self) -> OutputCounts {
        *self.counts.lock().unwrap()
    }

    fn next_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.counts.lock().unwrap().geometry += 1;
        let mut geometries = self.geometries.lock().unwrap();
        match geometries.len() {
            0 => Err(TrailError::new(TrailErrorCode::Internal, "Missing test geometry.")),
            1 => Ok(geometries[0]),
            _ => Ok(geometries.remove(0)),
        }
    }

    fn accessibility_node() -> AndroidRunnerAccessibilityNode {
        AndroidRunnerAccessibilityNode {
            index: 0,
            parent_index: None,
            depth: 0,
            role: Some("window".to_owned()),
            subrole: None,
            label: Some("Output".to_owned()),
            identifier: Some("output-root".to_owned()),
            value: None,
            help: None,
            placeholder: None,
            role_description: None,
            frame_in_screen_points: None,
            enabled: Some(true),
            focused: Some(false),
            selected: Some(false),
            traits_raw: Some(0),
            secure: false,
            heading: None,
            checkable: None,
            checked: None,
            class_name: None,
            package_name: None,
        }
    }
}

impl Capabilities for OutputRawConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn AndroidRunnerAccessibilityToolsConnection>(|| self.clone())
            .offer::<dyn AndroidRunnerClipboardToolsConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for OutputRawConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.counts.lock().unwrap().ping += 1;
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.counts.lock().unwrap().shutdown += 1;
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerRecoverableConnection for OutputRawConnection {
    async fn recover_absence(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerOutputConnection for OutputRawConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.next_geometry()
    }

    async fn capture_perception(&self, request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.counts.lock().unwrap().perception += 1;
        if let Some(error) = &self.perception_error {
            return Err(error.clone());
        }
        let geometry = self.next_geometry()?;
        Ok(PlatformPerceptionObservation::new(
            request.application_id,
            geometry,
            vec![PlatformPerceptionNode::new(
                0,
                None,
                PerceptionRole::Application,
                "Application",
                geometry.viewport_in_screen_points,
                true,
            )],
        ))
    }
}

#[async_trait]
impl InputConnection for OutputRawConnection {
    async fn perform_input(&self, _request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.input_started.notify_one();
        if self.block_input {
            self.input_released.notified().await;
        }
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: 1,
            touches: Vec::new(),
        })
    }
}

impl AndroidRunnerSessionCapabilityConnection for OutputRawConnection {}

#[async_trait]
impl AndroidRunnerAccessibilityToolsConnection for OutputRawConnection {
    async fn capture_accessibility_tree(
        &self,
        _maximum_node_count: i64,
        _maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilitySnapshot> {
        Ok(AndroidRunnerAccessibilitySnapshot {
            geometry: self.next_geometry()?,
            nodes: vec![Self::accessibility_node()],
            application_id: None,
            truncation_reason: None,
        })
    }

    async fn hit_test_accessibility(
        &self,
        _point: NormalizedPoint,
        _maximum_node_count: i64,
        _maximum_depth: i64,
    ) -> TrailResult<AndroidRunnerAccessibilityHitTest> {
        Ok(AndroidRunnerAccessibilityHitTest {
            geometry: self.next_geometry()?,
            node: Some(Self::accessibility_node()),
        })
    }
}

#[async_trait]
impl AndroidRunnerClipboardToolsConnection for OutputRawConnection {
    async fn read_clipboard(&self) -> TrailResult<String> {
        Ok("clipboard".to_owned())
    }

    async fn write_clipboard(&self, text: String) -> TrailResult<usize> {
        Ok(text.len())
    }
}

/// The same Runner without the accessibility and clipboard tool surfaces.
struct OutputRawConnectionWithoutRunnerTools {
    base: Arc<OutputRawConnection>,
}

impl Capabilities for OutputRawConnectionWithoutRunnerTools {}

#[async_trait]
impl DeviceSessionConnection for OutputRawConnectionWithoutRunnerTools {
    async fn ping(&self) -> TrailResult<()> {
        self.base.ping().await
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.base.shutdown().await
    }
}

#[async_trait]
impl AndroidRunnerRecoverableConnection for OutputRawConnectionWithoutRunnerTools {
    async fn recover_absence(&self) -> SessionTeardownReport {
        self.base.recover_absence().await
    }
}

#[async_trait]
impl AndroidRunnerOutputConnection for OutputRawConnectionWithoutRunnerTools {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.base.screen_geometry().await
    }

    async fn capture_perception(&self, request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.base.capture_perception(request).await
    }
}

#[async_trait]
impl InputConnection for OutputRawConnectionWithoutRunnerTools {
    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.base.perform_input(request).await
    }
}

impl AndroidRunnerSessionCapabilityConnection for OutputRawConnectionWithoutRunnerTools {}

struct OutputScreenshotExecutor {
    results: Mutex<Vec<AndroidScreenshotCommandResult>>,
    command_count: Mutex<usize>,
}

impl OutputScreenshotExecutor {
    fn new(results: Vec<AndroidScreenshotCommandResult>) -> Arc<Self> {
        Arc::new(Self { results: Mutex::new(results), command_count: Mutex::default() })
    }

    fn command_count(&self) -> usize {
        *self.command_count.lock().unwrap()
    }
}

#[async_trait]
impl AndroidScreenshotCommandExecuting for OutputScreenshotExecutor {
    async fn run(
        &self,
        _command: AndroidScreenshotCommand,
        _timeout: Duration,
    ) -> Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError> {
        *self.command_count.lock().unwrap() += 1;
        let mut results = self.results.lock().unwrap();
        if results.is_empty() {
            return Err(AndroidScreenshotCommandExecutionError::SubprocessFailed);
        }
        Ok(results.remove(0))
    }
}

struct AdvancingOutputScreenshotExecutor {
    results: Mutex<Vec<AndroidScreenshotCommandResult>>,
    clock: Arc<FakeRuntimeClock>,
    advance_after_first: u64,
    timeouts: Mutex<Vec<u64>>,
}

#[async_trait]
impl AndroidScreenshotCommandExecuting for AdvancingOutputScreenshotExecutor {
    async fn run(
        &self,
        _command: AndroidScreenshotCommand,
        timeout: Duration,
    ) -> Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError> {
        let count = {
            let mut timeouts = self.timeouts.lock().unwrap();
            timeouts.push(u64::try_from(timeout.as_nanos()).unwrap());
            timeouts.len()
        };
        let result = {
            let mut results = self.results.lock().unwrap();
            if results.is_empty() {
                return Err(AndroidScreenshotCommandExecutionError::SubprocessFailed);
            }
            results.remove(0)
        };
        if count == 1 {
            self.clock.advance_by(self.advance_after_first);
        }
        Ok(result)
    }
}

struct BlockingOutputScreenshotExecutor {
    result: AndroidScreenshotCommandResult,
    started: Notify,
    released: Notify,
}

#[async_trait]
impl AndroidScreenshotCommandExecuting for BlockingOutputScreenshotExecutor {
    async fn run(
        &self,
        _command: AndroidScreenshotCommand,
        _timeout: Duration,
    ) -> Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError> {
        self.started.notify_one();
        self.released.notified().await;
        Ok(self.result.clone())
    }
}
