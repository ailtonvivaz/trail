use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tokio::sync::Semaphore;
use trail_base::{DeviceNamespace, TrailErrorCode, TrailResult};
use trail_diagnostics::{
    PerformanceNote, PerformanceSample, PerformanceSampleRequest, PerformanceTargetSource, PerformanceToolProvider,
};
use trail_tools::{ToolCapabilityId, ToolCapabilityStatus};

use super::support::{Outcome, ScriptedExecutor, Session, UDID, exited, output, provider};
use crate::{IosProcessMeasurement, IosProcessSampling, IosSimulatorDiagnosticsProvider, byte_rate};

struct RecordingSampler {
    measurement: Option<IosProcessMeasurement>,
    processes: Mutex<Vec<i64>>,
}

#[async_trait]
impl IosProcessSampling for RecordingSampler {
    async fn sample(&self, process_id: i64) -> Option<IosProcessMeasurement> {
        self.processes.lock().unwrap().push(process_id);
        self.measurement.clone()
    }
}

fn measurement() -> IosProcessMeasurement {
    IosProcessMeasurement {
        cpu_percent: 12.5,
        resident_memory_bytes: 8_388_608,
        physical_footprint_bytes: Some(7_340_032),
        peak_physical_footprint_bytes: Some(9_437_184),
        virtual_memory_bytes: Some(67_108_864),
        wired_memory_bytes: Some(1_048_576),
        thread_count: Some(12),
        running_thread_count: Some(2),
        file_descriptor_count: Some(48),
        disk_read_bytes: Some(4_096),
        disk_written_bytes: Some(8_192),
        disk_read_bytes_per_second: Some(256.0),
        disk_written_bytes_per_second: Some(512.0),
        open_socket_count: Some(5),
        established_connection_count: Some(3),
    }
}

struct Fixture {
    session: Session,
    executor: Arc<ScriptedExecutor>,
    sampler: Arc<RecordingSampler>,
    provider: IosSimulatorDiagnosticsProvider,
}

impl Fixture {
    async fn new(outcomes: impl IntoIterator<Item = Outcome>, measurement: Option<IosProcessMeasurement>) -> Self {
        let executor = ScriptedExecutor::new(outcomes);
        let sampler = Arc::new(RecordingSampler { measurement, processes: Mutex::default() });
        let provider = provider(executor.clone()).with_process_sampler(sampler.clone());
        Self { session: Session::open().await, executor, sampler, provider }
    }

    async fn sample(&self, application_id: Option<&str>, process_id: Option<i64>) -> TrailResult<PerformanceSample> {
        let request = PerformanceSampleRequest::new(application_id.map(str::to_owned), process_id).unwrap();
        self.provider.sample_performance(&request, &self.session.context()).await
    }
}

#[tokio::test]
async fn an_explicit_pid_wins_without_a_target_lookup() {
    let fixture = Fixture::new([], Some(measurement())).await;
    let sample = fixture.sample(Some("com.example.App"), Some(777)).await.unwrap();

    assert_eq!(sample.selected_process_id, Some(777));
    assert_eq!(sample.application_id.as_deref(), Some("com.example.App"));
    assert_eq!(sample.target_source, PerformanceTargetSource::ExplicitProcess);
    let metrics = &sample.metrics;
    assert_eq!(metrics.cpu_percent, Some(12.5));
    assert_eq!(metrics.resident_memory_bytes, Some(8_388_608));
    let memory = metrics.memory.as_ref().unwrap();
    assert_eq!(memory.physical_footprint_bytes, Some(7_340_032));
    assert_eq!(memory.peak_physical_footprint_bytes, Some(9_437_184));
    assert_eq!(memory.virtual_memory_bytes, Some(67_108_864));
    assert_eq!(memory.wired_memory_bytes, Some(1_048_576));
    let process = metrics.process.as_ref().unwrap();
    assert_eq!(
        (process.thread_count, process.running_thread_count, process.file_descriptor_count),
        (Some(12), Some(2), Some(48))
    );
    let disk = metrics.disk_io.as_ref().unwrap();
    assert_eq!((disk.read_bytes, disk.written_bytes_per_second), (Some(4_096), Some(512.0)));
    let network = metrics.network.as_ref().unwrap();
    assert_eq!((network.open_socket_count, network.established_connection_count), (Some(5), Some(3)));
    assert!(metrics.frames.is_none());
    assert!(metrics.hang.is_none());
    let codes: Vec<&str> = sample.diagnostics.iter().map(|diagnostic| diagnostic.code.as_str()).collect();
    for code in [
        "ios_performance_frames_unavailable",
        "ios_performance_hang_unavailable",
        "ios_performance_network_throughput_unavailable",
    ] {
        assert!(codes.contains(&code), "{code}");
    }
    assert!(fixture.executor.commands().is_empty());
    assert_eq!(*fixture.sampler.processes.lock().unwrap(), [777]);
}

#[tokio::test]
async fn a_bundle_resolves_through_launchctl_before_sampling() {
    let fixture =
        Fixture::new([output("611\t0\tUIKitApplication:com.example.App[abcd][rb-legacy]\n")], Some(measurement()))
            .await;
    let sample = fixture.sample(Some("com.example.App"), None).await.unwrap();

    assert_eq!(sample.selected_process_id, Some(611));
    assert_eq!(sample.target_source, PerformanceTargetSource::Application);
    assert_eq!(fixture.executor.commands()[0].arguments, ["simctl", "spawn", UDID, "launchctl", "list"]);
    assert_eq!(*fixture.sampler.processes.lock().unwrap(), [611]);
}

#[tokio::test]
async fn a_failed_application_lookup_is_not_a_stopped_app() {
    let fixture = Fixture::new([exited(1, "", "launchctl unavailable")], Some(measurement())).await;
    let error = fixture.sample(Some("com.example.App"), None).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
}

#[tokio::test]
async fn the_foreground_app_is_replayed_from_the_front_board_history() {
    let history = "[com.apple.FrontBoard:Process] [app<com.example.Old>:40] Setting process visibility to: Foreground
[com.apple.FrontBoard:Process] [app<com.apple.chrono.WidgetRenderer-Default>:50] Setting process visibility to: Foreground
[com.apple.FrontBoard:Process] [app<com.example.New>:60] Setting process visibility to: Foreground
[com.apple.FrontBoard:Process] [app<com.example.Old>:40] Setting process visibility to: Background";
    let fixture = Fixture::new([output(history)], Some(measurement())).await;
    let sample = fixture.sample(None, None).await.unwrap();

    assert_eq!(sample.selected_process_id, Some(60));
    assert_eq!(sample.application_id.as_deref(), Some("com.example.New"));
    assert_eq!(sample.target_source, PerformanceTargetSource::Foreground);
    assert!(fixture.executor.commands()[0].arguments.contains(&"10m".to_owned()));
}

#[tokio::test]
async fn a_failed_foreground_lookup_is_not_absent_metrics() {
    let fixture = Fixture::new([exited(1, "", "FrontBoard unavailable")], Some(measurement())).await;
    let error = fixture.sample(None, None).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
}

#[tokio::test]
async fn a_missing_target_or_process_leaves_metrics_absent() {
    let no_target = Fixture::new([output("")], Some(measurement())).await;
    let unresolved = no_target.sample(None, None).await.unwrap();
    assert_eq!(unresolved.target_source, PerformanceTargetSource::Unresolved);
    assert_eq!(unresolved.selected_process_id, None);
    assert_eq!(unresolved.metrics.cpu_percent, None);
    assert_eq!(unresolved.metrics.resident_memory_bytes, None);

    let vanished = Fixture::new([], None).await;
    let missing = vanished.sample(None, Some(99)).await.unwrap();
    assert_eq!(missing.selected_process_id, Some(99));
    assert_eq!(missing.metrics.cpu_percent, None);
    assert_eq!(missing.note_code, Some(PerformanceNote::ProcessUnavailable));
}

#[test]
fn byte_rates_need_a_counter_that_did_not_go_back() {
    assert_eq!(byte_rate(Some(1_000), Some(1_500), 250_000_000), Some(2_000.0));
    assert_eq!(byte_rate(Some(1_500), Some(1_000), 250_000_000), None);
    assert_eq!(byte_rate(None, Some(1_000), 250_000_000), None);
}

/// Holds each sample until the test releases it.
struct GatedSampler {
    started: Semaphore,
    release: Semaphore,
    running: AtomicUsize,
    most_running: AtomicUsize,
}

#[async_trait]
impl IosProcessSampling for GatedSampler {
    async fn sample(&self, _process_id: i64) -> Option<IosProcessMeasurement> {
        let running = self.running.fetch_add(1, Ordering::SeqCst) + 1;
        self.most_running.fetch_max(running, Ordering::SeqCst);
        self.started.add_permits(1);
        self.release.acquire().await.unwrap().forget();
        self.running.fetch_sub(1, Ordering::SeqCst);
        Some(IosProcessMeasurement { cpu_percent: 1.0, resident_memory_bytes: 1_024, ..Default::default() })
    }
}

#[tokio::test]
async fn copies_of_the_provider_serialize_samples_of_one_target() {
    let sampler = Arc::new(GatedSampler {
        started: Semaphore::new(0),
        release: Semaphore::new(0),
        running: AtomicUsize::new(0),
        most_running: AtomicUsize::new(0),
    });
    let provider = provider(ScriptedExecutor::new([])).with_process_sampler(sampler.clone());
    let session = Session::open().await;
    let request = PerformanceSampleRequest::new(None, Some(777)).unwrap();
    let start = || {
        let (provider, request, context) = (provider.clone(), request.clone(), session.context());
        tokio::spawn(async move { provider.sample_performance(&request, &context).await })
    };

    let first = start();
    sampler.started.acquire().await.unwrap().forget();
    let second = start();
    tokio::task::yield_now().await;
    sampler.release.add_permits(1);
    assert_eq!(first.await.unwrap().unwrap().metrics.cpu_percent, Some(1.0));
    sampler.started.acquire().await.unwrap().forget();
    sampler.release.add_permits(1);
    assert_eq!(second.await.unwrap().unwrap().metrics.cpu_percent, Some(1.0));
    assert_eq!(sampler.most_running.load(Ordering::SeqCst), 1);
}

#[test]
fn the_catalog_lists_app_data_logs_and_performance_as_ready() {
    let capabilities = IosSimulatorDiagnosticsProvider::capabilities();
    assert_eq!(
        capabilities.iter().map(|capability| capability.id).collect::<Vec<_>>(),
        [ToolCapabilityId::AppData, ToolCapabilityId::Logs, ToolCapabilityId::Performance]
    );
    for capability in &capabilities {
        assert_eq!(capability.status, ToolCapabilityStatus::Ready);
        assert!(capability.diagnostic.is_none());
        assert!(capability.operations.iter().all(|operation| operation.diagnostic.is_none()));
    }
    let operations: Vec<&str> = capabilities[1].operations.iter().map(|operation| operation.id.as_str()).collect();
    assert_eq!(operations, ["backfill", "follow"]);
    assert_eq!(capabilities[2].operations.len(), 1);
    assert_eq!(DeviceNamespace::IosSimulator.as_str(), "ios-simulator");
}
