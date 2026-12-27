//! A scripted physical device, and a Session over it.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use trail_base::{
    Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState, DeviceTransport,
    PhysicalDeviceConnection,
};
use trail_ios_device_contracts::*;
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOwnerRequest, SessionReadiness,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{
    RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter, SessionHandle,
};

use crate::IosDeviceDiagnosticsClock;

pub(super) const EXAMPLE_APP_PATH: &str = "/private/var/containers/Bundle/Application/X/Example.app";
pub(super) const EXAMPLE_EXECUTABLE: &str = "file:///private/var/containers/Bundle/Application/X/Example.app/Example";

pub(super) fn example_app() -> IosDeviceInstalledApp {
    IosDeviceInstalledApp::new("com.example.app", "Example", EXAMPLE_APP_PATH)
}

pub(super) fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, "00008130-001C").unwrap()
}

pub(super) fn process(pid: u32, executable: &str) -> IosDeviceProcess {
    IosDeviceProcess { pid, executable: Some(executable.to_owned()) }
}

pub(super) fn log_entry(pid: u32, level: &str, message: &str) -> IosDeviceLogEntry {
    IosDeviceLogEntry {
        pid,
        thread_id: 7,
        timestamp_micros: 1_764_000_000_123_456,
        level: level.to_owned(),
        process: "Example".to_owned(),
        process_path: format!("{EXAMPLE_APP_PATH}/Example"),
        image: "Example".to_owned(),
        subsystem: Some("com.example.app".to_owned()),
        category: Some("net".to_owned()),
        message: message.to_owned(),
        truncated: false,
    }
}

pub(super) fn batch(entries: Vec<IosDeviceLogEntry>) -> IosDeviceLogBatch {
    IosDeviceLogBatch { entries, dropped: 0, malformed: 0 }
}

pub(super) fn at(seconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(seconds)
}

/// A clock the test moves.
#[derive(Clone)]
pub(super) struct TestClock(Arc<Mutex<SystemTime>>);

impl TestClock {
    pub(super) fn new(start: SystemTime) -> Self {
        Self(Arc::new(Mutex::new(start)))
    }

    pub(super) fn now(&self) -> SystemTime {
        *self.0.lock().unwrap()
    }

    pub(super) fn advance(&self, seconds: u64) {
        *self.0.lock().unwrap() += Duration::from_secs(seconds);
    }

    pub(super) fn closure(&self) -> IosDeviceDiagnosticsClock {
        let clock = self.clone();
        Arc::new(move || clock.now())
    }
}

/// Waits for a state another task reaches, at most five seconds; false when it never held.
pub(super) async fn eventually(condition: impl Fn() -> bool) -> bool {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while tokio::time::Instant::now() < deadline {
        if condition() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    condition()
}

#[derive(Default)]
pub(super) struct FakeChannel {
    closes: AtomicUsize,
}

impl FakeChannel {
    pub(super) fn close_count(&self) -> usize {
        self.closes.load(Ordering::SeqCst)
    }

    pub(super) fn is_closed(&self) -> bool {
        self.close_count() > 0
    }
}

#[async_trait]
impl IosDeviceChannel for FakeChannel {
    async fn close(&self) -> Result<(), IosDeviceServiceFailure> {
        self.closes.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

#[derive(Default)]
pub(super) struct Script {
    pub apps: Vec<IosDeviceInstalledApp>,
    pub processes: Vec<IosDeviceProcess>,
    pub files: BTreeMap<String, Vec<u8>>,
    pub selected_application_id: Option<String>,
    /// Fails the installed-app reading only.
    pub installed_apps_failure: Option<IosDeviceServiceFailure>,
    /// Fails both the app and the process reading.
    pub resolve_failure: Option<IosDeviceServiceFailure>,
    /// Fails the log stream, the archive and the performance channels.
    pub failure: Option<IosDeviceServiceFailure>,
    pub archive_bytes: i64,
    pub sysmon: Vec<String>,
    pub graphics: Vec<String>,
}

#[derive(Default)]
pub(super) struct Record {
    pub installed_apps_reads: usize,
    pub process_reads: usize,
    pub selected_reads: usize,
    pub list_calls: usize,
    pub pulled: Vec<String>,
    pub stream_pids: Vec<Option<u32>>,
    pub stream_lines: Vec<IosDeviceLogLines>,
    pub archives: Vec<(SystemTime, u64, PathBuf)>,
    pub log_channels: Vec<Arc<FakeChannel>>,
    pub sysmon_pids: Vec<Option<u32>>,
    pub graphics_opens: usize,
    pub performance_channels: Vec<Arc<FakeChannel>>,
    pub termination_channels: Vec<Arc<FakeChannel>>,
    log_handlers: Vec<IosDeviceChannelEventHandler>,
    termination_handlers: BTreeMap<u32, IosDeviceChannelEventHandler>,
}

#[derive(Default)]
struct Shared {
    script: Script,
    record: Record,
}

/// One scripted device: apps, processes, crash files, the log, termination and performance
/// channels, and every connection the providers borrow. Clones are the same device.
#[derive(Clone, Default)]
pub(super) struct FakeDevice {
    shared: Arc<Mutex<Shared>>,
    pub(super) attachments: Arc<IosDeviceGenerationAttachments>,
    pub(super) activity: Arc<IosDeviceActivitySignal>,
    pub(super) selections: Arc<IosDeviceActivitySignal>,
}

impl FakeDevice {
    pub(super) fn new(script: Script) -> Self {
        let device = Self::default();
        device.shared().script = script;
        device
    }

    fn shared(&self) -> MutexGuard<'_, Shared> {
        self.shared.lock().unwrap()
    }

    pub(super) fn script<R>(&self, change: impl FnOnce(&mut Script) -> R) -> R {
        change(&mut self.shared().script)
    }

    pub(super) fn record<R>(&self, read: impl FnOnce(&Record) -> R) -> R {
        read(&self.shared().record)
    }

    pub(super) fn push(&self, event: IosDeviceChannelEvent) {
        let handlers = self.shared().record.log_handlers.clone();
        for handler in handlers {
            handler(event.clone());
        }
    }

    pub(super) fn push_batch(&self, batch: &IosDeviceLogBatch) {
        self.push(IosDeviceChannelEvent::Element(serde_json::to_vec(batch).unwrap()));
    }

    pub(super) fn watched_pids(&self) -> Vec<u32> {
        self.shared().record.termination_handlers.keys().copied().collect()
    }

    /// The device reports `pid` ended: one element, then the end.
    pub(super) fn terminate(&self, pid: u32, signal: i32, core_dump: bool) {
        let handler = self.shared().record.termination_handlers.get(&pid).cloned();
        if let Some(handler) = handler {
            let status = format!(
                r#"{{"pid":{pid},"terminatingSignal":{signal},"wasCoreDumpCreated":{core_dump},"exitCode":null}}"#
            );
            handler(IosDeviceChannelEvent::Element(status.into_bytes()));
            handler(IosDeviceChannelEvent::Ended(None));
        }
    }

    /// The channel of `pid` ends with no status (the link dropped).
    pub(super) fn drop_channel(&self, pid: u32) {
        let handler = self.shared().record.termination_handlers.get(&pid).cloned();
        if let Some(handler) = handler {
            handler(IosDeviceChannelEvent::Ended(Some(IosDeviceServiceFailure::Other("link dropped".into()))));
        }
    }
}

impl Capabilities for FakeDevice {}

#[async_trait]
impl IosDeviceServices for FakeDevice {
    async fn installed_apps(&self, _: bool) -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure> {
        let mut shared = self.shared();
        shared.record.installed_apps_reads += 1;
        match shared.script.installed_apps_failure.clone().or_else(|| shared.script.resolve_failure.clone()) {
            Some(failure) => Err(failure),
            None => Ok(shared.script.apps.clone()),
        }
    }

    async fn launch_app(
        &self,
        _: &str,
        _: &[String],
        _: &HashMap<String, String>,
        _: bool,
    ) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure> {
        Err(unused())
    }

    async fn running_processes(&self) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure> {
        let mut shared = self.shared();
        shared.record.process_reads += 1;
        match shared.script.resolve_failure.clone() {
            Some(failure) => Err(failure),
            None => Ok(shared.script.processes.clone()),
        }
    }

    async fn signal_process(
        &self,
        _: u32,
        _: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        Err(unused())
    }

    async fn uninstall_app(&self, _: &str) -> Result<(), IosDeviceServiceFailure> {
        Err(unused())
    }

    async fn install_app(&self, _: &Path) -> Result<(), IosDeviceServiceFailure> {
        Err(unused())
    }

    async fn app_details(&self, _: &str) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure> {
        Err(unused())
    }

    async fn app_icon(&self, _: &str, _: i64) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure> {
        Err(unused())
    }

    async fn list_files(&self, _: &IosDeviceFileDomain, _: &str) -> Result<Vec<String>, IosDeviceServiceFailure> {
        let mut shared = self.shared();
        shared.record.list_calls += 1;
        Ok(shared.script.files.keys().cloned().collect())
    }

    async fn pull_file(
        &self,
        _: &IosDeviceFileDomain,
        path: &str,
        destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure> {
        let data = {
            let mut shared = self.shared();
            shared.record.pulled.push(path.to_owned());
            shared.script.files.get(path).cloned()
        };
        let data = data.ok_or_else(|| IosDeviceServiceFailure::Refused("no such file".into()))?;
        std::fs::write(destination, &data).map_err(|error| IosDeviceServiceFailure::Other(error.to_string()))?;
        Ok(data.len() as i64)
    }

    async fn open_termination_monitor(
        &self,
        pid: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let channel = Arc::new(FakeChannel::default());
        let mut shared = self.shared();
        shared.record.termination_channels.push(channel.clone());
        shared.record.termination_handlers.insert(pid, events);
        Ok(channel)
    }
}

fn unused() -> IosDeviceServiceFailure {
    IosDeviceServiceFailure::Unsupported("unused in these tests".into())
}

#[async_trait]
impl IosDeviceLogServices for FakeDevice {
    async fn open_log_stream(
        &self,
        pid: Option<u32>,
        lines: IosDeviceLogLines,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let channel = Arc::new(FakeChannel::default());
        let mut shared = self.shared();
        shared.record.stream_pids.push(pid);
        shared.record.stream_lines.push(lines);
        if let Some(failure) = shared.script.failure.clone() {
            return Err(failure);
        }
        shared.record.log_handlers.push(events);
        shared.record.log_channels.push(channel.clone());
        Ok(channel)
    }

    async fn write_log_archive(
        &self,
        since: SystemTime,
        size_limit_bytes: u64,
        destination: &Path,
    ) -> Result<i64, IosDeviceServiceFailure> {
        let mut shared = self.shared();
        shared.record.archives.push((since, size_limit_bytes, destination.to_owned()));
        match shared.script.failure.clone() {
            Some(failure) => Err(failure),
            None => Ok(shared.script.archive_bytes),
        }
    }
}

#[async_trait]
impl IosDevicePerformanceServices for FakeDevice {
    async fn open_sysmon(
        &self,
        pid: Option<u32>,
        _: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let (channel, samples) = {
            let mut shared = self.shared();
            shared.record.sysmon_pids.push(pid);
            if let Some(failure) = shared.script.failure.clone() {
                return Err(failure);
            }
            let channel = Arc::new(FakeChannel::default());
            shared.record.performance_channels.push(channel.clone());
            (channel, shared.script.sysmon.clone())
        };
        for sample in samples {
            events(IosDeviceChannelEvent::Element(sample.into_bytes()));
        }
        Ok(channel)
    }

    async fn open_graphics(
        &self,
        _: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let (channel, samples) = {
            let mut shared = self.shared();
            shared.record.graphics_opens += 1;
            if let Some(failure) = shared.script.failure.clone() {
                return Err(failure);
            }
            let channel = Arc::new(FakeChannel::default());
            shared.record.performance_channels.push(channel.clone());
            (channel, shared.script.graphics.clone())
        };
        for sample in samples {
            events(IosDeviceChannelEvent::Element(sample.into_bytes()));
        }
        Ok(channel)
    }
}

#[async_trait]
impl IosDeviceLogsConnection for FakeDevice {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(self.clone()))
    }

    fn log_services(&self) -> Result<Arc<dyn IosDeviceLogServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(self.clone()))
    }

    fn activity(&self) -> Arc<IosDeviceActivitySignal> {
        self.activity.clone()
    }

    fn selected_application_changes(&self) -> EventStream<()> {
        self.selections.subscribe()
    }

    async fn selected_application_id(&self) -> Option<String> {
        let mut shared = self.shared();
        shared.record.selected_reads += 1;
        shared.script.selected_application_id.clone()
    }

    fn attachments(&self) -> Arc<IosDeviceGenerationAttachments> {
        self.attachments.clone()
    }
}

#[async_trait]
impl IosDeviceStateToolsConnection for FakeDevice {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(self.clone()))
    }

    fn location_services(&self) -> Result<Arc<dyn IosDeviceLocationServices>, IosDeviceServiceFailure> {
        Err(unused())
    }

    fn clipboard_services(&self) -> Result<Arc<dyn IosDeviceClipboardServices>, IosDeviceServiceFailure> {
        Err(unused())
    }

    fn configuration_services(&self) -> Result<Arc<dyn IosDeviceConfigurationServices>, IosDeviceServiceFailure> {
        Err(unused())
    }

    fn performance_services(&self) -> Result<Arc<dyn IosDevicePerformanceServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(self.clone()))
    }

    fn offered_services(&self) -> Vec<String> {
        Vec::new()
    }
}

/// The Session's connection over a [`FakeDevice`].
pub(super) struct FakeConnection {
    pub device: FakeDevice,
    /// `device_services()` itself fails (the crash provider borrows only that).
    pub services_failure: Option<IosDeviceServiceFailure>,
}

impl Capabilities for FakeConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn IosDeviceLogsConnection>(|| Arc::new(self.device.clone()));
        request.offer::<dyn IosDeviceStateToolsConnection>(|| Arc::new(self.device.clone()));
        request.offer::<dyn IosDeviceCrashConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for FakeConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

impl IosDeviceCrashConnection for FakeConnection {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        match &self.services_failure {
            Some(failure) => Err(failure.clone()),
            None => Ok(Arc::new(self.device.clone())),
        }
    }

    fn expected_exits(&self) -> Arc<IosDeviceExpectedExits> {
        Arc::new(IosDeviceExpectedExits::default())
    }
}

struct FakeAdapter {
    device: DeviceDescriptor,
    connection: Arc<FakeConnection>,
}

impl Capabilities for FakeAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for FakeAdapter {
    fn adapter_id(&self) -> String {
        "ios-device-diagnostics-test".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for FakeAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosDevice
    }

    async fn resolve_device(&self, target: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *target != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unknown device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _: &DeviceDescriptor,
        _: &GenerationToken,
        _: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(self.connection.clone())
    }

    async fn recover_session_absence(&self, _: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

pub(super) fn runtime(connection: FakeConnection) -> Arc<RuntimeCoordinator> {
    let mut init = DeviceDescriptorInit::new(device_id(), "iPhone", "iOS 27.3", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-physical".to_owned());
    init.session_readiness = SessionReadiness::Ready;
    init.physical_connection = Some(
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone16,1", None, None).unwrap(),
    );
    let adapter = FakeAdapter { device: DeviceDescriptor::new(init).unwrap(), connection: Arc::new(connection) };
    RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new("daemon-diagnostics-test", vec![Arc::new(adapter)]))
        .unwrap()
}

pub(super) async fn open_session(runtime: &Arc<RuntimeCoordinator>) -> SessionHandle {
    let owner = SessionOwnerRequest::new(
        SessionClientKind::Test,
        "diagnostics-test",
        "tools.test",
        "correlation-diagnostics-test",
        None,
    )
    .unwrap();
    runtime.open_session(&device_id(), &owner).await.unwrap()
}
