//! `trail crash list`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, parsed, run};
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
                occurred_at: Timestamp::from_unix_seconds(1_800_000_000).unwrap(),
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

#[test]
fn crash_show_takes_full_and_a_wait() {
    let show = parsed(&["crash", "show", "01J", "--full", "--wait", "20"]).unwrap();
    assert!(show.starts_with("CrashShowCommand {"), "{show}");
    assert!(show.contains("full: true") && show.contains("wait: Some(20)"), "{show}");
}

#[test]
fn since_takes_a_duration_or_an_iso_8601_instant() {
    let now = Timestamp::from_unix_seconds(1_800_000_000).unwrap();
    let at = |seconds| Timestamp::from_unix_seconds(seconds).unwrap();
    assert_eq!(CrashListQuery::since_parsing("10m", now.0).unwrap(), at(1_800_000_000 - 600));
    assert_eq!(CrashListQuery::since_parsing("2h", now.0).unwrap(), at(1_800_000_000 - 7_200));
    assert_eq!(CrashListQuery::since_parsing("2027-01-15T08:00:00Z", now.0).unwrap(), at(1_800_000_000));
    assert!(CrashListQuery::since_parsing("yesterday", now.0).is_err());
}
