//! `trail tools`.

#[macro_use]
mod support;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    ResponseMetadata, SafeDiagnostic, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityReport,
    ToolCapabilityStatus, ToolOperationAvailability, TrailProtocolVersion,
};

struct Fake {
    harness: Harness,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn diagnostic(code: &str, message: &str) -> Option<SafeDiagnostic> {
    Some(SafeDiagnostic { code: code.to_owned(), message: message.to_owned(), fields: Vec::new() })
}

fn operation(name: &str) -> ToolOperationAvailability {
    ToolOperationAvailability {
        operation_id: name.to_owned(),
        status: ToolCapabilityStatus::Unavailable,
        diagnostic: diagnostic("operation_not_implemented", &format!("The {name} operation is not implemented.")),
    }
}

fn capability(id: ToolCapabilityId, operations: &[&str]) -> ToolCapabilityAvailability {
    ToolCapabilityAvailability {
        capability_id: id,
        status: ToolCapabilityStatus::Unavailable,
        operations: operations.iter().map(|name| operation(name)).collect(),
        diagnostic: diagnostic("not_implemented", "The slice is not implemented."),
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn tool_capabilities(&self, device_id: &str) -> TrailClientResult<ToolCapabilityReport> {
        self.harness.record(format!("tools:{device_id}"));
        Ok(ToolCapabilityReport {
            provider_id: "ios-simulator-tools".to_owned(),
            device_id: device_id.to_owned(),
            session_id: "session-tools".to_owned(),
            generation: 1,
            capabilities: vec![
                capability(ToolCapabilityId::Logs, &["follow", "backfill"]),
                capability(ToolCapabilityId::Performance, &["sample"]),
            ],
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "corr-tools".to_owned(),
            },
        })
    }
}

fn fake() -> Fake {
    Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios-simulator:explicit") }
}

#[tokio::test]
async fn tools_uses_the_device_precedence_and_prints_the_report_as_json() {
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios-simulator:environment") };
    assert_eq!(run(&fake, &["tools", "--device", "ios-simulator:explicit", "--json"]).await, 0);

    assert_eq!(fake.harness.calls(), ["tools:ios-simulator:explicit"]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], "tools");
    assert_eq!(envelope["status"], "success");
    assert_eq!(envelope["data"]["providerId"], "ios-simulator-tools");
    assert!(fake.harness.errors().contains("diagnostic [not_implemented]"));
    assert!(!fake.harness.errors().contains("operation_not_implemented"));
    let operations = envelope["data"]["capabilities"][0]["operations"].as_array().unwrap();
    assert!(operations.iter().any(|operation| operation["operationId"] == "follow"));
    assert!(operations.iter().any(|operation| !operation["diagnostic"].is_null()));
}

#[tokio::test]
async fn tools_prints_sorted_lines() {
    let fake = fake();
    assert_eq!(run(&fake, &["tools"]).await, 0);
    assert_eq!(
        fake.harness.output(),
        "logs\tunavailable\tbackfill=unavailable,follow=unavailable\nperformance\tunavailable\tsample=unavailable\n"
    );
}
