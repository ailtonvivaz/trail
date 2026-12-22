//! `trail crash list`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    CrashCompleteness, CrashDiscovery, CrashKind, CrashListQuery, CrashListResult, CrashPendingReason,
    CrashProcessRole, CrashSummary, ResponseMetadata, Timestamp, TrailProtocolVersion,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    query: Mutex<Option<CrashListQuery>>,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn list_crashes(&self, query: CrashListQuery) -> TrailClientResult<CrashListResult> {
        *locked(&self.query) = Some(query);
        Ok(CrashListResult {
            crashes: vec![CrashSummary {
                id: "01JCRASH000000000000000000".to_owned(),
                device_id: "ios-simulator:fixture".to_owned(),
                application_id: Some("com.example.app".to_owned()),
                process_name: "Example".to_owned(),
                process_id: Some(42),
                process_role: CrashProcessRole::Application,
                discovery: CrashDiscovery::Live,
                kind: CrashKind::SwiftFatal,
                completeness: CrashCompleteness::Provisional,
                pending_reason: Some(CrashPendingReason::AwaitingSystemReport),
                occurred_at: Timestamp::from_unix_seconds(1_800_000_000),
                exception: None,
                message: Some("Fatal error: boom".to_owned()),
                application: None,
                frames: Vec::new(),
            }],
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "crashes".to_owned(),
            },
        })
    }
}

#[tokio::test]
async fn crash_list_sends_the_filters_and_prints_each_crashs_own_words() {
    let fake = Fake { harness: Harness::new(), ..Fake::default() };
    let arguments = ["crash", "list", "--app", "com.example.app", "--all"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let query = locked(&fake.query).clone().unwrap();
    assert_eq!(query.application_id.as_deref(), Some("com.example.app"));
    assert!(query.include_system);
    let output = fake.harness.output();
    for expected in ["01JCRASH000000000000000000", "Fatal error: boom", "awaiting_system_report"] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
}
