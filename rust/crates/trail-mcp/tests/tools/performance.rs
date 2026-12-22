//! `sample_performance`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client_models::PerformanceSample;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::daemon::{metadata, model, tool};
use crate::more_support::{Log, Session, property_names, set};

const TOOL: &str = "sample_performance";

type Invocation = (String, Option<String>, Option<i64>);

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn sample() -> PerformanceSample {
    model(json!({
        "deviceId": "ios:canonical",
        "sessionId": "session-performance",
        "generation": 4,
        "capturedAt": "2001-01-01T00:02:03Z",
        "applicationId": "com.example.app",
        "selectedProcessId": 4242,
        "targetSource": "explicitProcess",
        "metrics": {
            "cpuPercent": 12.5,
            "residentMemoryBytes": 1_048_576,
            "memory": {
                "physicalFootprintBytes": 1, "peakPhysicalFootprintBytes": 2, "virtualMemoryBytes": 3,
                "wiredMemoryBytes": 4, "totalPssBytes": 5, "javaHeapBytes": 6, "nativeHeapBytes": 7,
                "graphicsBytes": 8, "codeBytes": 9, "stackBytes": 10, "systemBytes": 11,
            },
            "process": { "threadCount": 12, "runningThreadCount": 3, "fileDescriptorCount": 40 },
            "diskIo": {
                "readBytes": 100, "writtenBytes": 200, "readBytesPerSecond": 1.5, "writtenBytesPerSecond": 2.5,
            },
            "network": {
                "receivedBytesPerSecond": 10.5, "sentBytesPerSecond": 4.5, "openSocketCount": 3,
                "establishedConnectionCount": 2,
            },
            "frames": {
                "jankPercent": 1.5, "droppedFrameCount": 2, "totalFrameCount": 600,
                "p50Milliseconds": 8.3, "p90Milliseconds": 12, "p95Milliseconds": 14, "p99Milliseconds": 20,
                "frameDeadlineMilliseconds": 16.7, "refreshRateHz": 60,
            },
            "hang": { "state": "stale", "observedStallMilliseconds": 250, "reasonCode": "main_thread_busy" },
        },
        "note": "One finite sample.",
        "diagnostics": [{
            "code": "perf_sample",
            "message": "Sample diagnostic.",
            "fields": [{ "key": "scope", "value": "application" }],
        }],
        "metadata": metadata(),
    }))
}

/// The sample as the tool answers it: `capturedAt` is a number, the seconds since 2001-01-01, as
/// the output schema declares.
fn expected() -> Value {
    let mut expected = serde_json::to_value(sample()).unwrap();
    expected["capturedAt"] = json!(123);
    expected
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn sample_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<i64>,
    ) -> TrailClientResult<PerformanceSample> {
        self.log.push((device_id.into(), application_id.map(str::to_owned), process_id));
        Ok(sample())
    }
}

#[test]
fn the_schema_matches_the_performance_sample() {
    let published = tool(TOOL);
    assert!(published.annotations.read_only_hint);
    assert!(!published.annotations.destructive_hint);
    assert!(published.annotations.idempotent_hint);
    assert!(!published.annotations.open_world_hint);

    let input = published.input_schema;
    assert_eq!(input["$schema"], DIALECT);
    assert_eq!(input["additionalProperties"], false);
    assert!(input.get("required").is_none());
    assert_eq!(property_names(&input), set(["applicationId", "deviceId", "processId"]));

    let output = published.output_schema.unwrap();
    assert_eq!(output["$schema"], DIALECT);
    assert_eq!(output["additionalProperties"], false);
    assert_eq!(output["properties"]["capturedAt"]["type"], "number");
    let metrics = &output["properties"]["metrics"];
    assert_eq!(metrics["additionalProperties"], false);
    assert!(metrics.get("required").is_none());
    assert_eq!(
        property_names(metrics),
        set([
            "cpuPercent", "diskIo", "frames", "hang", "memory", "network", "process", "residentMemoryBytes",
        ])
    );
}

#[tokio::test]
async fn default_and_explicit_targets_dispatch_exactly_once_each() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:environment")).await;

    let by_default = session.call(TOOL, json!({})).await;
    let arguments = json!({ "deviceId": "ios:explicit", "applicationId": "com.example.app", "processId": 4242 });
    let explicit = session.call(TOOL, arguments).await;

    assert_eq!(by_default.output(), &expected());
    assert_eq!(explicit.output(), &expected());
    assert_eq!(
        client.log.entries(),
        [
            ("ios:environment".to_owned(), None, None),
            ("ios:explicit".to_owned(), Some("com.example.app".to_owned()), Some(4242)),
        ]
    );
}

#[tokio::test]
async fn unknown_fields_and_invalid_types_fail_before_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    session.call(TOOL, json!({ "processId": "4242" })).await.refusal();
    let unknown = session.call(TOOL, json!({ "sampleWindow": 5 })).await;
    assert_eq!(unknown.refusal(), "Unknown argument: sampleWindow.");
    assert_eq!(client.log.entries(), []);
}
