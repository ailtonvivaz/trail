//! `trail logs`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, locked, parsed, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    DeviceDescriptor, DeviceEnvironment, DeviceList, DeviceObservedState, DevicePlatform, LogBackfillResult,
    LogBackfillScope, LogEntry, LogSeverity, LogSource, ResponseMetadata, SafeDiagnostic, SessionReadiness,
    TrailErrorDetail, TrailProtocolVersion,
};

#[derive(Debug, Clone)]
struct Request {
    device_id: String,
    scope: String,
    application_id: Option<String>,
    limit: i64,
    lookback_seconds: i64,
}

#[derive(Default)]
struct Fake {
    harness: Harness,
    devices: Vec<&'static str>,
    entries: Vec<LogEntry>,
    diagnostics: Vec<SafeDiagnostic>,
    request: Mutex<Option<Request>>,
}

impl Fake {
    fn new(devices: &[&'static str]) -> Self {
        Self { harness: Harness::new(), devices: devices.to_vec(), entries: vec![entry()], ..Self::default() }
    }

    fn request(&self) -> Request {
        locked(&self.request).clone().unwrap()
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn entry() -> LogEntry {
    LogEntry {
        raw: "2026-08-02 Trail[42:7] ready".to_owned(),
        source_timestamp: Some("2026-08-02T12:00:00Z".to_owned()),
        source_level: Some("Notice".to_owned()),
        severity: LogSeverity::Notice,
        message: "ready".to_owned(),
        tag: Some("Trail".to_owned()),
        process: Some("Trail".to_owned()),
        subsystem: Some("com.example.trail".to_owned()),
        category: Some("lifecycle".to_owned()),
        process_id: Some(42),
        thread_id: Some(7),
        source: LogSource::System,
        javascript: None,
    }
}

fn metadata(correlation_id: &str) -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: correlation_id.to_owned() }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn devices(&self) -> TrailClientResult<DeviceList> {
        self.harness.record("devices");
        let devices = self
            .devices
            .iter()
            .map(|identifier| DeviceDescriptor {
                device_id: (*identifier).to_owned(),
                reference: (*identifier).to_owned(),
                platform: DevicePlatform::Ios,
                environment: DeviceEnvironment::Simulator,
                name: (*identifier).to_owned(),
                runtime: "iOS 27.2".to_owned(),
                hardware_model: None,
                model_name: None,
                manufacturer: None,
                observed_state: DeviceObservedState::Started,
                boot_identity: Some(format!("boot-{identifier}")),
                session_readiness: SessionReadiness::Ready,
                diagnostic: None,
                screen_reader: None,
                physical_connection: None,
                observed_monotonic_nanoseconds: 1,
                holder: None,
                presence: None,
                is_known: false,
                last_seen_milliseconds: None,
                last_transport: None,
                display_state: None,
                usage: None,
            })
            .collect();
        Ok(DeviceList {
            devices,
            diagnostics: Vec::new(),
            not_configured: Vec::new(),
            configuration_required: false,
            metadata: metadata("corr-log-devices"),
        })
    }

    async fn read_log_backfill(
        &self,
        device_id: &str,
        scope: trail_api::LogBackfillScope,
        application_id: Option<&str>,
        limit: i64,
        lookback_seconds: i64,
        _source: Option<trail_api::LogSource>,
    ) -> TrailClientResult<LogBackfillResult> {
        self.harness.record(format!("logs:{device_id}"));
        let scope = format!("{scope:?}");
        *locked(&self.request) = Some(Request {
            device_id: device_id.to_owned(),
            scope: scope.clone(),
            application_id: application_id.map(str::to_owned),
            limit,
            lookback_seconds,
        });
        Ok(LogBackfillResult {
            device_id: device_id.to_owned(),
            session_id: "session-logs".to_owned(),
            generation: 3,
            scope: if scope == "Device" { LogBackfillScope::Device } else { LogBackfillScope::Application },
            application_id: application_id.map(str::to_owned),
            limit,
            lookback_seconds,
            source: None,
            entries: self.entries.clone(),
            truncated: true,
            dropped_line_count: 4,
            diagnostics: self.diagnostics.clone(),
            coverage_start: None,
            metadata: metadata("corr-logs"),
        })
    }
}

#[tokio::test]
async fn logs_uses_shared_device_precedence_and_app_scoped_defaults() {
    let mut fake = Fake::new(&["ios:explicit", "ios:environment"]);
    fake.harness.variables.insert("TRAIL_DEVICE".to_owned(), "ios:environment".to_owned());
    let arguments = ["logs", "--device", "ios:explicit", "--app", "com.example.Trail"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["logs:ios:explicit"]);
    let request = fake.request();
    assert_eq!(request.device_id, "ios:explicit");
    assert_eq!(request.scope, "Application");
    assert_eq!(request.application_id.as_deref(), Some("com.example.Trail"));
    assert_eq!((request.limit, request.lookback_seconds), (200, 30));
    assert!(fake.harness.output().contains("severity=notice"));
    assert_eq!(fake.harness.errors(), "");
}

#[tokio::test]
async fn logs_without_app_uses_the_device_scope() {
    let mut fake = Fake::new(&["ios:environment"]);
    fake.harness.variables.insert("TRAIL_DEVICE".to_owned(), "ios:environment".to_owned());
    assert_eq!(run(&fake, &["logs", "--limit", "17", "--seconds", "9"]).await, 0, "{}", fake.harness.errors());
    let request = fake.request();
    assert_eq!(request.device_id, "ios:environment");
    assert_eq!(request.scope, "Device");
    assert_eq!(request.application_id, None);
    assert_eq!((request.limit, request.lookback_seconds), (17, 9));
}

#[tokio::test]
async fn json_emits_the_complete_typed_response_while_response_diagnostics_use_stderr() {
    let mut fake = Fake::new(&["ios:one"]);
    fake.diagnostics = vec![SafeDiagnostic {
        code: "log_output_truncated".to_owned(),
        message: "The bounded log output omitted older entries.".to_owned(),
        fields: vec![TrailErrorDetail::new("droppedLineCount", "4")],
    }];
    assert_eq!(run(&fake, &["logs", "--json"]).await, 0, "{}", fake.harness.errors());
    let envelope = fake.harness.json();
    assert_eq!(envelope["schemaVersion"], json!(1));
    assert_eq!(envelope["command"], json!("logs"));
    assert_eq!(envelope["status"], json!("success"));
    let data = &envelope["data"];
    assert_eq!(data["deviceId"], json!("@started"));
    assert_eq!(data["sessionId"], json!("session-logs"));
    assert_eq!(data["scope"], json!("device"));
    assert_eq!(data["limit"], json!(200));
    assert_eq!(data["lookbackSeconds"], json!(30));
    assert_eq!(data["truncated"], json!(true));
    assert_eq!(data["droppedLineCount"], json!(4));
    assert_eq!(data["entries"].as_array().map(Vec::len), Some(1));
    assert_eq!(data["entries"][0]["raw"], json!(entry().raw));
    assert_eq!(data["entries"][0]["message"], json!(entry().message));
    assert_eq!(data["diagnostics"][0]["code"], json!("log_output_truncated"));
    assert!(fake.harness.errors().contains("diagnostic [log_output_truncated]"));
}

#[tokio::test]
async fn human_output_is_one_terminal_safe_deterministic_line_per_log_entry() {
    let mut fake = Fake::new(&["ios:one"]);
    fake.entries = vec![LogEntry {
        raw: "raw\n\u{1B}[31m".to_owned(),
        message: "hello\t\"Trail\"\\\rworld".to_owned(),
        tag: Some("tag\none".to_owned()),
        process: Some("Trail\u{202E}".to_owned()),
        category: Some("ui".to_owned()),
        ..entry()
    }];
    assert_eq!(run(&fake, &["logs"]).await, 0, "{}", fake.harness.errors());
    let expected = concat!(
        r#"timestamp="2026-08-02T12:00:00Z" level="Notice" severity=notice source=system "#,
        r#"process="Trail\u{202E}" pid=42 thread=7 subsystem="com.example.trail" category="ui" "#,
        r#"tag="tag\none" message="hello\t\"Trail\"\\\rworld" raw="raw\n\u{1B}[31m""#,
        "\n",
    );
    assert_eq!(fake.harness.output(), expected);
}

#[tokio::test]
async fn invalid_bounds_fail_with_typed_errors_before_device_discovery() {
    for (arguments, field) in
        [(["logs", "--limit", "0", "--json"], "limit"), (["logs", "--seconds", "301", "--json"], "lookbackSeconds")]
    {
        let fake = Fake::new(&["ios:one"]);
        assert_ne!(run(&fake, &arguments).await, 0);
        assert_eq!(fake.harness.calls(), Vec::<String>::new());
        let error = fake.harness.json()["error"].clone();
        assert_eq!(error["code"], json!("invalid_argument"));
        let details = error["details"].as_array().cloned().unwrap_or_else(Vec::<Value>::new);
        assert!(details.iter().any(|detail| detail["key"] == "field" && detail["value"] == field), "{details:?}");
        assert!(fake.harness.errors().contains("error [invalid_argument]"));
    }
}

#[test]
fn logs_exposes_finite_backfill_and_forward_follow_options() {
    let line = |arguments: &[&str]| parsed(arguments).unwrap_or_else(|exit| panic!("{}", exit.stderr));
    let logs = line(&[
        "logs",
        "--device",
        "ios:one",
        "--app",
        "com.example.Trail",
        "--limit",
        "12",
        "--seconds",
        "8",
        "--json",
    ]);
    assert!(logs.starts_with("LogsCommand {"), "{logs}");
    for expected in
        ["device: Some(\"ios:one\")", "app: Some(\"com.example.Trail\")", "limit: 12", "seconds: 8", "json: true"]
    {
        assert!(logs.contains(expected), "{expected}: {logs}");
    }
    let followed = line(&["logs", "--follow"]);
    assert!(followed.contains("follow: true"), "{followed}");
}
