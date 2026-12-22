use std::sync::Arc;
use std::time::Duration;

use trail_base::testing::FakeRuntimeClock;
use trail_base::{TrailErrorCode, TrailResult};
use trail_diagnostics::{
    PerformanceNote, PerformanceSample, PerformanceSampleRequest, PerformanceTargetSource, PerformanceToolProvider,
};

use super::support::{BOOT, FakeAdb, OTHER_BOOT, Outcome, Session, exit, on_device, output, provider};

const APP: &str = "com.example_app.release";

fn cpu_arguments(pid: u64) -> Vec<String> {
    let script = format!(
        "cat /proc/{pid}/stat; echo '@@@'; cat /proc/stat; echo '@@@'; cat /proc/{pid}/status 2>/dev/null; echo '@@@'; ls /proc/{pid}/fd 2>/dev/null | wc -l; echo '@@@'; cat /proc/{pid}/io 2>/dev/null; true"
    );
    on_device(&["shell", &script])
}

fn memory_arguments(target: &str) -> Vec<String> {
    on_device(&["shell", "dumpsys", "meminfo", target])
}

fn frame_arguments() -> Vec<String> {
    on_device(&["shell", "dumpsys", "gfxinfo", APP, "framestats"])
}

fn cpu_snapshot(process: u64, system: u64, pid: u64) -> Outcome {
    output(&format!(
        "{pid} (app) S 1 1 1 0 -1 0 0 0 0 0 {process} 0
@@@
cpu  {system} 0 0 0 0 0 0 0 0 0
@@@
Name:\tapp
Threads:\t18
@@@
73
@@@
read_bytes: 4096
write_bytes: 8192
"
    ))
}

const MEMORY: &str = "Java Heap:      1000
Native Heap:    2000
Code:            300
Stack:           100
Graphics:        400
System:          500
TOTAL PSS:      12345";

const FRAMES: &str = "Total frames rendered: 120
Janky frames: 12 (10.00%)
50th percentile: 8ms
90th percentile: 12ms
95th percentile: 16ms
99th percentile: 24ms";

/// Samples, moving the fake clock over every sampling window the sample waits for.
async fn sample(adb: Arc<FakeAdb>, request: PerformanceSampleRequest) -> TrailResult<PerformanceSample> {
    let session = Session::open().await;
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let mut provider = provider(adb);
    provider.clock = clock.clone();
    let context = session.context();
    tokio::select! {
        sample = provider.sample_performance(&request, &context) => sample,
        () = async {
            loop {
                clock.wait_for_pending_sleeps(1).await;
                clock.advance_by(Duration::from_millis(100).as_nanos() as u64);
            }
        } => unreachable!(),
    }
}

fn request(application_id: Option<&str>, process_id: Option<i64>) -> PerformanceSampleRequest {
    PerformanceSampleRequest::new(application_id.map(str::to_owned), process_id).unwrap()
}

fn codes(sample: &PerformanceSample) -> Vec<&str> {
    sample.diagnostics.iter().map(|diagnostic| diagnostic.code.as_str()).collect()
}

#[tokio::test]
async fn an_explicit_pid_uses_an_in_sample_delta_and_total_pss_without_a_pid_lookup() {
    let adb = FakeAdb::new();
    adb.script(cpu_arguments(555), [cpu_snapshot(150, 1000, 555), cpu_snapshot(200, 1100, 555)]);
    adb.script(memory_arguments("555"), [output(MEMORY)]);
    adb.script(frame_arguments(), [output(FRAMES)]);

    let sample = sample(adb.clone(), request(Some(APP), Some(555))).await.unwrap();

    assert_eq!(sample.selected_process_id, Some(555));
    assert_eq!(sample.application_id.as_deref(), Some(APP));
    assert_eq!(sample.target_source, PerformanceTargetSource::ExplicitProcess);
    assert_eq!(sample.metrics.cpu_percent, Some(50.0));
    assert_eq!(sample.metrics.resident_memory_bytes, Some(12_641_280));
    assert_eq!(sample.metrics.memory.as_ref().and_then(|memory| memory.java_heap_bytes), Some(1_024_000));
    let process = sample.metrics.process.as_ref().unwrap();
    assert_eq!((process.thread_count, process.file_descriptor_count), (Some(18), Some(73)));
    let disk = sample.metrics.disk_io.as_ref().unwrap();
    assert_eq!((disk.read_bytes, disk.read_bytes_per_second), (Some(4_096), Some(0.0)));
    assert!(sample.metrics.network.is_none() && sample.metrics.hang.is_none());
    let frames = sample.metrics.frames.as_ref().unwrap();
    assert_eq!((frames.jank_percent, frames.p95_milliseconds), (Some(10.0), Some(16.0)));
    assert!(codes(&sample).contains(&"android_performance_hang_unavailable"));
    assert!(codes(&sample).contains(&"android_performance_network_unavailable"));
    assert_eq!(sample.note_code, None);
    assert!(!adb.arguments().iter().any(|arguments| arguments.contains(&"pidof".to_owned())));
    assert_eq!(adb.count(&cpu_arguments(555)), 2);
    assert_eq!(adb.count(&memory_arguments("555")), 1);
    assert_eq!(adb.count(&frame_arguments()), 1);
}

#[tokio::test]
async fn unavailable_metrics_of_an_application_target_stay_absent() {
    let adb = FakeAdb::new();
    adb.script(on_device(&["shell", "pidof", APP]), [output("777\n")]);
    adb.script(cpu_arguments(777), [output("malformed")]);
    adb.script(memory_arguments(APP), [output("No process memory available\n")]);
    adb.script(frame_arguments(), [output("Total frames rendered: 0\n")]);

    let sample = sample(adb, request(Some(APP), None)).await.unwrap();

    assert_eq!(sample.selected_process_id, Some(777));
    assert_eq!(sample.target_source, PerformanceTargetSource::Application);
    assert_eq!(sample.metrics.cpu_percent, None);
    assert_eq!(sample.metrics.resident_memory_bytes, None);
    assert!(sample.metrics.memory.is_none() && sample.metrics.frames.is_none());
    for code in [
        "android_performance_memory_unavailable",
        "android_performance_resident_memory_unavailable",
        "android_performance_frames_unavailable",
    ] {
        assert!(codes(&sample).contains(&code), "{code}");
    }
    assert_eq!(sample.note_code, Some(PerformanceNote::MetricsUnavailable));
}

#[tokio::test]
async fn a_stale_cpu_counter_has_its_own_delta_diagnostic() {
    let adb = FakeAdb::new();
    adb.script(cpu_arguments(903), [cpu_snapshot(150, 1_000, 903), cpu_snapshot(140, 1_100, 903)]);
    adb.script(memory_arguments("903"), [output("TOTAL PSS: 100\n")]);

    let sample = sample(adb, request(None, Some(903))).await.unwrap();

    assert_eq!(sample.metrics.cpu_percent, None);
    assert_eq!(sample.metrics.resident_memory_bytes, Some(102_400));
    assert!(codes(&sample).contains(&"android_performance_cpu_unavailable"));
}

#[tokio::test]
async fn missing_and_stopped_targets_are_unresolved_without_invented_zeros() {
    let empty = sample(FakeAdb::new(), request(None, None)).await.unwrap();
    assert_eq!(empty.target_source, PerformanceTargetSource::Unresolved);
    assert_eq!(empty.selected_process_id, None);
    assert_eq!((empty.metrics.cpu_percent, empty.metrics.resident_memory_bytes), (None, None));
    assert_eq!(empty.note_code, Some(PerformanceNote::NoApplicationSelected));

    let adb = FakeAdb::new();
    adb.script(on_device(&["shell", "pidof", "com.example.Stopped"]), [exit(1, "", "")]);
    let absent = sample(adb, request(Some("com.example.Stopped"), None)).await.unwrap();
    assert_eq!(absent.target_source, PerformanceTargetSource::Unresolved);
    assert_eq!(absent.application_id.as_deref(), Some("com.example.Stopped"));
    assert_eq!(absent.selected_process_id, None);
    assert_eq!((absent.metrics.cpu_percent, absent.metrics.resident_memory_bytes), (None, None));
    assert_eq!(absent.note_code, Some(PerformanceNote::ApplicationNotRunning));
}

#[tokio::test]
async fn a_boot_swap_prevents_publishing_a_resolved_or_unresolved_sample() {
    let adb = FakeAdb::new();
    adb.boot_identities(&[OTHER_BOOT]);
    adb.script(cpu_arguments(555), [cpu_snapshot(150, 1000, 555), cpu_snapshot(200, 1100, 555)]);
    adb.script(memory_arguments("555"), [output("TOTAL PSS: 12345\n")]);
    for request in [request(None, Some(555)), request(None, None)] {
        let error = sample(adb.clone(), request).await.unwrap_err();

        assert_eq!(error.code, TrailErrorCode::DeviceChanged);
        assert!(error.retryable);
        assert_eq!(error.detail_value("expectedBootIdentity"), Some(BOOT));
        assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
    }
}

#[tokio::test]
async fn timeouts_and_transport_failures_are_never_degraded_into_absent_metrics() {
    let adb = FakeAdb::new();
    adb.script(cpu_arguments(901), [Outcome::TimedOut]);
    adb.script(memory_arguments("901"), [output("TOTAL PSS: 100\n")]);
    adb.script(cpu_arguments(902), [output("malformed")]);
    adb.script(memory_arguments("902"), [Outcome::Failed]);

    let timeout = sample(adb.clone(), request(None, Some(901))).await.unwrap_err();
    let transport = sample(adb, request(None, Some(902))).await.unwrap_err();

    assert_eq!((timeout.code, timeout.retryable), (TrailErrorCode::Timeout, true));
    assert_eq!((transport.code, transport.retryable), (TrailErrorCode::HostTransportUnavailable, true));
}

#[tokio::test]
async fn dropping_the_sample_in_its_cpu_window_never_reads_again() {
    let adb = FakeAdb::new();
    adb.script(cpu_arguments(888), [cpu_snapshot(10, 100, 888)]);
    adb.script(memory_arguments("888"), [output("TOTAL PSS: 100\n")]);
    let session = Session::open().await;
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let mut provider = provider(adb.clone());
    provider.clock = clock.clone();
    let (context, request) = (session.context(), request(None, Some(888)));

    tokio::select! {
        sample = provider.sample_performance(&request, &context) => panic!("finished: {sample:?}"),
        () = clock.wait_for_pending_sleeps(1) => {}
    }

    assert_eq!(adb.count(&cpu_arguments(888)), 1);
}
