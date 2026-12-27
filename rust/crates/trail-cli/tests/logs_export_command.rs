//! `trail logs export`.

use crate::support;

use async_trait::async_trait;
use serde_json::json;
use support::{Harness, host_path, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{LogArchiveExport, ResponseMetadata, TrailProtocolVersion};

struct Fake {
    harness: Harness,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn export_log_archive(
        &self,
        device_id: &str,
        lookback_seconds: Option<i64>,
        destination_directory: &str,
    ) -> TrailClientResult<LogArchiveExport> {
        self.harness.record(format!("{device_id} {lookback_seconds:?} {destination_directory}"));
        Ok(LogArchiveExport {
            path: format!("{destination_directory}/device-x.logarchive"),
            bytes: 3_145_728,
            duration_milliseconds: 41_000,
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "corr-export".to_owned(),
            },
        })
    }
}

#[tokio::test]
async fn the_device_lookback_and_destination_reach_the_export_wherever_the_device_flag_sits() {
    for arguments in [
        ["logs", "export", "--device", "ios:phone", "--archive", "/tmp/trail-archives", "--lookback", "120"],
        ["logs", "--device", "ios:phone", "export", "--archive", "/tmp/trail-archives", "--lookback", "120"],
    ] {
        let fake = Fake { harness: Harness::new() };
        assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
        assert_eq!(fake.harness.calls(), [format!("ios:phone Some(120) {}", host_path("/tmp/trail-archives"))]);
        let archive = format!("{}/device-x.logarchive", host_path("/tmp/trail-archives"));
        assert_eq!(fake.harness.output(), format!("{archive}\n  3.0 MB in 41.0 s\n"));
    }
}

#[tokio::test]
async fn without_a_lookback_the_whole_archive_is_asked_for_and_json_carries_the_result() {
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:env") };
    assert_eq!(run(&fake, &["logs", "export", "--archive", "/tmp/a", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), [format!("ios:env None {}", host_path("/tmp/a"))]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("logs.export"));
    assert_eq!(envelope["data"]["path"], json!(format!("{}/device-x.logarchive", host_path("/tmp/a"))));
    assert_eq!(envelope["data"]["bytes"], json!(3_145_728));
}

#[tokio::test]
async fn a_lookback_below_one_second_fails_before_any_call() {
    let fake = Fake { harness: Harness::new() };
    assert_ne!(run(&fake, &["logs", "export", "--archive", "/tmp/a", "--lookback", "0", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    assert_eq!(fake.harness.json()["error"]["code"], json!("invalid_argument"));
}

#[tokio::test]
async fn a_relative_archive_is_resolved_against_the_current_directory() {
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:env") };
    assert_eq!(run(&fake, &["logs", "export", "--archive", "out"]).await, 0);
    assert_eq!(fake.harness.calls(), [format!("ios:env None {}", host_path("/Users/dev/work/out"))]);
}
