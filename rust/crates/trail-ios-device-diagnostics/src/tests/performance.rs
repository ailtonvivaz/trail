use std::time::Duration;

use trail_base::TrailErrorCode;
use trail_diagnostics::{PerformanceNote, PerformanceSampleRequest, PerformanceTargetSource};
use trail_ios_device_contracts::{IosDeviceServiceFailure, IosDeviceSysmonProcess};

use super::support::*;
use crate::{
    IosDeviceCallError, IosDeviceDiagnosticsProvider, IosDevicePerformanceMapper, IosDevicePerformanceReading,
};

fn process_row(cpu: f64) -> String {
    format!(
        concat!(
            r#"{{"timestampMicros":1,"system":{{"cpuTotalLoad":30,"enabledCpus":6}},"process":{{"pid":412,"#,
            r#""name":"Example","cpuUsage":{},"physFootprintBytes":50000000,"residentBytes":80000000,"#,
            r#""virtualBytes":400000000,"threadCount":24,"diskReadBytes":1000,"diskWrittenBytes":2000}}}}"#
        ),
        cpu
    )
}

fn graphics(timestamp: i64, fps: f64, in_use: u64) -> String {
    format!(
        concat!(
            r#"{{"timestampMicros":{},"fps":{},"gpuAllocatedBytes":0,"gpuInUseBytes":{},"#,
            r#""gpuDriverInUseBytes":0,"gpuBundle":"","recoveryCount":0}}"#
        ),
        timestamp, fps, in_use
    )
}

fn device(sysmon: Vec<String>, graphics: Vec<String>) -> FakeDevice {
    FakeDevice::new(Script {
        apps: vec![example_app()],
        processes: vec![process(412, EXAMPLE_EXECUTABLE)],
        sysmon,
        graphics,
        ..Script::default()
    })
}

async fn read(
    fake: &FakeDevice,
    application_id: Option<&str>,
    process_id: Option<i64>,
    selected: Option<&str>,
    timeout: Duration,
) -> Result<IosDevicePerformanceReading, IosDeviceCallError> {
    let request = PerformanceSampleRequest::new(application_id.map(str::to_owned), process_id).unwrap();
    IosDeviceDiagnosticsProvider::read_performance(
        &request,
        fake,
        &device_id(),
        selected.map(str::to_owned),
        500,
        timeout,
    )
    .await
}

fn opened(fake: &FakeDevice) -> usize {
    fake.record(|record| record.sysmon_pids.len() + record.graphics_opens)
}

fn has(reading: &IosDevicePerformanceReading, code: &str) -> bool {
    reading.diagnostics.iter().any(|diagnostic| diagnostic.code == code)
}

fn field<'a>(reading: &'a IosDevicePerformanceReading, code: &str, key: &str) -> Option<&'a str> {
    let diagnostic = reading.diagnostics.iter().find(|diagnostic| diagnostic.code == code)?;
    diagnostic.fields.iter().find(|field| field.key == key).map(|field| field.value.as_str())
}

const SECOND: Duration = Duration::from_secs(1);
const SHORT: Duration = Duration::from_millis(300);

#[tokio::test]
async fn an_application_is_resolved_and_sampled() {
    let fake = device(vec![process_row(1.0), process_row(12.5)], vec![graphics(1, 30.0, 0), graphics(2, 59.5, 7)]);
    let reading = read(&fake, Some("com.example.app"), None, None, SECOND).await.unwrap();
    assert_eq!(reading.source, PerformanceTargetSource::Application);
    assert_eq!(reading.process_id, Some(412));
    assert_eq!(fake.record(|record| record.sysmon_pids.clone()), [Some(412)]);
    assert_eq!(reading.metrics.cpu_percent, Some(12.5));
    assert_eq!(reading.metrics.resident_memory_bytes, Some(80_000_000));
    assert_eq!(reading.metrics.memory.as_ref().and_then(|memory| memory.physical_footprint_bytes), Some(50_000_000));
    assert_eq!(reading.metrics.process.as_ref().and_then(|process| process.thread_count), Some(24));
    assert_eq!(reading.metrics.disk_io.as_ref().and_then(|disk| disk.written_bytes), Some(2_000));
    assert_eq!(field(&reading, "ios_device_graphics_sample", "framesPerSecond"), Some("59.5"));
    // Both channels are closed afterwards: nothing keeps sampling on the device.
    let closes: Vec<usize> =
        fake.record(|record| record.performance_channels.iter().map(|channel| channel.close_count()).collect());
    assert_eq!(closes, [1, 1]);
}

#[tokio::test]
async fn an_application_not_running_is_unresolved_and_opens_nothing() {
    let fake = device(Vec::new(), Vec::new());
    fake.script(|script| script.processes.clear());
    let reading = read(&fake, Some("com.example.app"), None, None, SECOND).await.unwrap();
    assert_eq!(reading.source, PerformanceTargetSource::Unresolved);
    assert_eq!(reading.process_id, None);
    assert_eq!(reading.note, Some(PerformanceNote::ApplicationNotRunning));
    assert_eq!(opened(&fake), 0);
}

#[tokio::test]
async fn an_application_not_installed_is_an_error() {
    let error = read(&device(Vec::new(), Vec::new()), Some("com.nope"), None, None, SECOND).await.unwrap_err();
    assert!(matches!(
        error,
        IosDeviceCallError::Trail(error) if error.code == TrailErrorCode::ApplicationNotInstalled
    ));
}

#[tokio::test]
async fn with_no_target_the_sample_is_unresolved() {
    let fake = device(Vec::new(), Vec::new());
    let reading = read(&fake, None, None, None, SECOND).await.unwrap();
    assert_eq!(reading.source, PerformanceTargetSource::Unresolved);
    assert_eq!(opened(&fake), 0);
}

#[tokio::test]
async fn the_selected_application_is_sampled_without_a_target() {
    let fake = device(vec![process_row(1.0), process_row(12.5)], Vec::new());
    let reading = read(&fake, None, None, Some("com.example.app"), SECOND).await.unwrap();
    assert_eq!(reading.source, PerformanceTargetSource::Application);
    assert_eq!(reading.application_id.as_deref(), Some("com.example.app"));
    assert_eq!(reading.process_id, Some(412));
}

#[tokio::test]
async fn a_pid_is_sampled_as_given_and_the_gaps_are_told() {
    let sparse = r#"{"timestampMicros":1,"system":{},"process":{"pid":900,"cpuUsage":3}}"#.to_owned();
    let fake = device(vec![sparse.clone(), sparse], Vec::new());
    let reading = read(&fake, None, Some(900), None, SHORT).await.unwrap();
    assert_eq!(reading.source, PerformanceTargetSource::ExplicitProcess);
    assert_eq!(reading.metrics.cpu_percent, Some(3.0));
    assert_eq!(reading.metrics.memory, None);
    assert!(has(&reading, "ios_device_performance_memory_unavailable"));
    assert!(has(&reading, "ios_device_performance_frames_device_wide"));
}

#[tokio::test]
async fn a_missing_process_row_is_diagnosed_not_invented() {
    let system = r#"{"timestampMicros":1,"system":{"cpuTotalLoad":30,"enabledCpus":6},"process":null}"#.to_owned();
    let fake = device(vec![system.clone(), system], vec![graphics(1, 30.0, 0)]);
    let reading = read(&fake, None, Some(412), None, SHORT).await.unwrap();
    assert_eq!(reading.source, PerformanceTargetSource::ExplicitProcess);
    assert_eq!(reading.metrics.cpu_percent, None);
    assert_eq!(reading.metrics.resident_memory_bytes, None);
    assert_eq!(reading.metrics.memory, None);
    assert_eq!(reading.metrics.process, None);
    assert_eq!(reading.metrics.disk_io, None);
    assert!(has(&reading, "ios_device_process_metrics_unavailable"));
    assert_eq!(field(&reading, "ios_device_system_sample", "cpuTotalLoad"), Some("30.0"));
    assert_eq!(field(&reading, "ios_device_system_sample", "enabledCpus"), Some("6"));
    assert!(has(&reading, "ios_device_graphics_sample"));
}

#[tokio::test]
async fn a_row_of_another_pid_is_never_used() {
    let other =
        r#"{"timestampMicros":1,"system":{},"process":{"pid":900,"cpuUsage":3,"residentBytes":10000000}}"#.to_owned();
    let fake = device(vec![other.clone(), other], Vec::new());
    let reading = read(&fake, None, Some(412), None, SHORT).await.unwrap();
    assert_eq!(reading.metrics.cpu_percent, None);
    assert_eq!(reading.metrics.resident_memory_bytes, None);
    assert!(has(&reading, "ios_device_process_metrics_unavailable"));
}

#[tokio::test]
async fn a_failure_to_open_the_cpu_channel_fails_the_call() {
    let fake = device(Vec::new(), Vec::new());
    fake.script(|script| script.failure = Some(IosDeviceServiceFailure::Unsupported("no hub".into())));
    let error = read(&fake, None, Some(412), None, SECOND).await.unwrap_err();
    assert!(matches!(error, IosDeviceCallError::Service(_)));
}

#[test]
fn zero_and_non_finite_counters_are_dropped() {
    let metrics = IosDevicePerformanceMapper::metrics(&IosDeviceSysmonProcess {
        pid: 1,
        cpu_usage: Some(f64::INFINITY),
        phys_footprint_bytes: Some(0),
        resident_bytes: Some(0),
        thread_count: Some(0),
        ..IosDeviceSysmonProcess::default()
    })
    .unwrap();
    assert_eq!(metrics.cpu_percent, None);
    assert_eq!(metrics.resident_memory_bytes, None);
    assert_eq!(metrics.memory, None);
    assert_eq!(metrics.process, None);
}
