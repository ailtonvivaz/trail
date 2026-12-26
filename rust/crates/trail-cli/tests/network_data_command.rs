//! `trail network condition`, `har`, `flows` and `body`.

#[macro_use]
mod support;

use std::path::PathBuf;
use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_api as api;
use trail_cli::environment::{DaemonEnvironment, NetworkBodyDirection, NetworkEnvironment};
use trail_client::TrailClientResult;
use trail_client_models::{
    NetworkBodyDescription, NetworkBodyReadResult, NetworkBodyReference, NetworkCondition, NetworkConditionProfile,
    NetworkConditionState, NetworkFlowQueryFilter, NetworkFlowQueryResult, NetworkHARExportResult, ResponseMetadata,
    TrailProtocolVersion,
};

/// "hello trail" compressed with gzip, and the digest of the compressed bytes.
const GZIP: [u8; 31] = [
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x28, 0x29, 0x4a,
    0xcc, 0xcc, 0x01, 0x00, 0x49, 0x85, 0x55, 0x85, 0x0b, 0x00, 0x00, 0x00,
];
const GZIP_DIGEST: &str = "783e6e282479848cb166d4905ef323050c73b25364ef24c882cb8cf139f001e3";

#[derive(Default)]
struct Fake {
    harness: Harness,
    conditions: Mutex<Vec<NetworkCondition>>,
}

fn fake() -> Fake {
    Fake { harness: Harness::new(), ..Fake::default() }
}

fn metadata(correlation_id: &str) -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: correlation_id.to_owned() }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

impl DaemonEnvironment for Fake {}

#[async_trait]
impl NetworkEnvironment for Fake {
    async fn apply_condition(
        &self,
        traffic_id: &str,
        condition: NetworkCondition,
    ) -> TrailClientResult<NetworkConditionState> {
        locked(&self.conditions).push(condition);
        Ok(NetworkConditionState::new(traffic_id, condition, 1, metadata("condition"))?)
    }

    async fn har(&self, traffic_id: &str) -> TrailClientResult<NetworkHARExportResult> {
        Ok(NetworkHARExportResult::new(traffic_id, br#"{"log":{}}"#.to_vec(), TrailProtocolVersion::CURRENT)?)
    }

    async fn flows(
        &self,
        device_id: Option<&str>,
        traffic_id: &str,
        operation: api::NetworkFlowQueryOperation,
        _flow_id: Option<&str>,
        limit: i64,
        filter: NetworkFlowQueryFilter,
    ) -> TrailClientResult<NetworkFlowQueryResult> {
        let text = |value: Option<String>| value.unwrap_or_else(|| "-".to_owned());
        self.harness.record(format!(
            "{}|{traffic_id}|{}|{limit}|{}|{}|{}|{}",
            device_id.unwrap_or("nil"),
            operation.as_str(),
            text(filter.host),
            text(filter.method),
            text(filter.status),
            text(filter.route),
        ));
        Ok(NetworkFlowQueryResult {
            device_id: "d".to_owned(),
            traffic_id: traffic_id.to_owned(),
            operation: trail_client_models::NetworkFlowQueryOperation::List,
            active: true,
            dropped_event_count: 0,
            flows: Vec::new(),
            events: Vec::new(),
            schemas: Vec::new(),
            metadata: metadata("flows"),
        })
    }

    async fn body(
        &self,
        traffic_id: &str,
        _flow_id: &str,
        _direction: NetworkBodyDirection,
    ) -> TrailClientResult<NetworkBodyReadResult> {
        let size = GZIP.len() as i64;
        let description =
            NetworkBodyDescription { content_encoding: Some("gzip".to_owned()), ..NetworkBodyDescription::default() };
        let reference = NetworkBodyReference::new(GZIP_DIGEST, size, size, description, false)?;
        Ok(NetworkBodyReadResult::new(traffic_id, reference, GZIP.to_vec(), TrailProtocolVersion::CURRENT)?)
    }
}

#[tokio::test]
async fn condition_apply_builds_a_custom_condition_and_a_preset_without_values() {
    let fake = fake();
    let preset = ["network", "condition", "apply", "--traffic", "c1", "--profile", "edge"];
    assert_eq!(run(&fake, &preset).await, 0, "{}", fake.harness.errors());
    let custom = [
        "network",
        "condition",
        "apply",
        "--traffic",
        "c1",
        "--profile",
        "custom",
        "--down",
        "300",
        "--latency",
        "250",
    ];
    assert_eq!(run(&fake, &custom).await, 0, "{}", fake.harness.errors());

    assert_eq!(
        *locked(&fake.conditions),
        [
            NetworkCondition::preset(NetworkConditionProfile::Edge).unwrap(),
            NetworkCondition::new(NetworkConditionProfile::Custom, 300, 0, 250, 0.0, false).unwrap(),
        ]
    );
    let output = fake.harness.output();
    assert!(output.contains("Network condition of c1: custom: down 300 kbps"), "{output}");
}

#[tokio::test]
async fn har_writes_the_archive_to_the_requested_file() {
    let fake = fake();
    let arguments = ["network", "har", "--traffic", "c1", "--output", "out/traffic.har", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());

    let written: Vec<PathBuf> = locked(&fake.harness.files).iter().map(|(path, _, _)| path.clone()).collect();
    assert_eq!(written, [PathBuf::from("/Users/dev/work/out/traffic.har")]);
    let output = fake.harness.output();
    assert!(output.contains(r#""byteCount":10"#), "{output}");
}

#[tokio::test]
async fn flows_list_passes_the_filters_and_needs_no_device() {
    let fake = fake();
    let arguments = [
        "network",
        "flows",
        "--traffic",
        "c1",
        "--host",
        "api.example.com",
        "--method",
        "post",
        "--status",
        "5xx",
        "--route",
        "/v2",
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["nil|c1|list|20|api.example.com|post|5xx|/v2"]);
}

#[tokio::test]
async fn invalid_detail_arguments_fail_before_any_network_call() {
    for extra in [&["--flow", "f", "--host", "x"][..], &[]] {
        let fake = fake();
        let mut arguments = vec!["network", "flows", "detail", "--traffic", "c1"];
        arguments.extend_from_slice(extra);
        // A usage error: the values given cannot be used.
        assert_eq!(run(&fake, &arguments).await, 64, "{extra:?}");
        assert_eq!(fake.harness.calls(), Vec::<String>::new(), "{extra:?}");
    }
}

#[tokio::test]
async fn body_decodes_a_gzip_response_by_default_and_keeps_the_captured_bytes_with_raw() {
    let arguments = ["network", "body", "--traffic", "c1", "--flow", "f1"];
    let decoded = fake();
    assert_eq!(run(&decoded, &arguments).await, 0, "{}", decoded.harness.errors());
    let output = decoded.harness.output();
    assert!(output.contains("hello trail"), "{output}");
    assert!(!output.contains("Binary body"), "{output}");

    let raw = fake();
    let mut arguments = arguments.to_vec();
    arguments.push("--raw");
    assert_eq!(run(&raw, &arguments).await, 0, "{}", raw.harness.errors());
    let output = raw.harness.output();
    assert!(output.contains("Binary body of 31 bytes"), "{output}");
}
