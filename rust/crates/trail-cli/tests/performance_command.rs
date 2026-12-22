//! `trail performance`.

#[macro_use]
mod support;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    PerformanceMetrics, PerformanceSample, PerformanceTargetSource, ResponseMetadata, Timestamp, TrailProtocolVersion,
};

struct Fake {
    harness: Harness,
    missing: bool,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new(), missing: false }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn sample_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<i64>,
    ) -> TrailClientResult<PerformanceSample> {
        self.harness.record(format!("{device_id} {application_id:?} {process_id:?}"));
        let missing = self.missing;
        Ok(PerformanceSample {
            device_id: device_id.to_owned(),
            session_id: "performance-session".to_owned(),
            generation: 1,
            captured_at: Timestamp::from_unix_seconds(1_700_000_000).unwrap(),
            application_id: application_id.filter(|_| !missing).map(str::to_owned),
            selected_process_id: process_id.filter(|_| !missing),
            target_source: if missing {
                PerformanceTargetSource::Unresolved
            } else {
                PerformanceTargetSource::ExplicitProcess
            },
            metrics: PerformanceMetrics {
                cpu_percent: (!missing).then_some(8.5),
                resident_memory_bytes: (!missing).then_some(16 * 1_048_576),
                ..PerformanceMetrics::default()
            },
            note: missing.then(|| "No process.".to_owned()),
            note_code: None,
            diagnostics: Vec::new(),
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "performance-cli".to_owned(),
            },
        })
    }
}

#[tokio::test]
async fn sample_forwards_the_pid_app_and_shared_device_selection() {
    let fake = Fake::new();
    let arguments =
        ["performance", "sample", "--device", "ios:explicit", "--app", "com.example.App", "--pid", "808"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), [r#"ios:explicit Some("com.example.App") Some(808)"#]);
    let output = fake.harness.output();
    assert!(output.contains("CPU: 8.5%"), "{output}");
    assert!(output.contains("Resident memory: 16.0 MiB"), "{output}");
}

#[tokio::test]
async fn sample_json_leaves_absent_metrics_out_instead_of_encoding_zero() {
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:one"), missing: true };
    assert_eq!(run(&fake, &["performance", "sample", "--json"]).await, 0, "{}", fake.harness.errors());
    let envelope = fake.harness.json();
    let payload = &envelope["data"];
    let metrics = payload["metrics"].as_object().unwrap();
    assert!(!metrics.contains_key("cpuPercent"));
    assert!(!metrics.contains_key("residentMemoryBytes"));
    assert!(!payload.as_object().unwrap().contains_key("selectedProcessId"));
    assert_eq!(payload["targetSource"], "unresolved");
}

#[tokio::test]
async fn an_invalid_pid_fails_before_any_device_call() {
    let fake = Fake::new();
    assert_ne!(run(&fake, &["performance", "sample", "--pid", "0", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    let output = fake.harness.output();
    assert!(output.contains("invalid_argument"), "{output}");
}
