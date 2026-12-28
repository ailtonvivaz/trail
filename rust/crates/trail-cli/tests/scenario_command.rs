//! `trail scenario`.

use crate::support;

use std::collections::BTreeMap;
use std::path::PathBuf;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::{DaemonEnvironment, ScenarioEnvironment};
use trail_client::{TrailCallConfirmation, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{TrailScenarioEvidence, TrailScenarioRunStart, TrailScenarioValidation};

struct Fake {
    harness: Harness,
    validation: &'static str,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, BatchEnvironment, UpdateEnvironment);

impl DaemonEnvironment for Fake {}

#[async_trait]
impl ScenarioEnvironment for Fake {
    async fn validate_scenario(&self, _source: &str, _file_name: &str) -> TrailClientResult<TrailScenarioValidation> {
        assert!(!TrailCallConfirmation::is_confirmed());
        Ok(serde_json::from_str(self.validation).unwrap())
    }

    async fn start_scenario(
        &self,
        device_id: &str,
        source: &str,
        _file_name: &str,
        _variables: &BTreeMap<String, String>,
        evidence: TrailScenarioEvidence,
    ) -> TrailClientResult<TrailScenarioRunStart> {
        assert_eq!(source, SOURCE);
        assert_eq!(device_id, "ios:one");
        self.harness.record(TrailCallConfirmation::is_confirmed().to_string());
        self.harness.record(format!("{evidence:?}"));
        Err(TrailClientError::new(
            TrailClientErrorCode::ClaimConflict,
            "A Scenario Run is already running on this device.",
        ))
    }
}

const SOURCE: &str = "name: Example\napp: com.example.app\nsteps:\n  - clearData";

fn scenario_file() -> PathBuf {
    let file = std::env::temp_dir().join(format!("{}.trail", uuid::Uuid::new_v4()));
    std::fs::write(&file, SOURCE).unwrap();
    file
}

#[tokio::test]
async fn run_confirm_reaches_the_start_as_the_confirmation_of_the_call() {
    for confirmed in [false, true] {
        let fake = Fake {
            harness: Harness::new(),
            validation: r#"{"valid":true,"diagnostics":[],"summary":{"name":"Example","app":"com.example.app","steps":1,"variables":[]}}"#,
        };
        let file = scenario_file();
        let mut arguments = vec!["scenario", "run", file.to_str().unwrap(), "--device", "ios:one"];
        if confirmed {
            arguments.push("--confirm");
        }
        assert_eq!(run(&fake, &arguments).await, 1);
        assert_eq!(fake.harness.calls(), [confirmed.to_string(), "Failure".to_owned()]);
        std::fs::remove_file(&file).unwrap();
    }
}

#[tokio::test]
async fn run_records_only_failures_unless_evidence_all_is_asked() {
    for (flag, expected) in [(None, "Failure"), (Some("failure"), "Failure"), (Some("all"), "All")] {
        let fake = Fake {
            harness: Harness::new(),
            validation: r#"{"valid":true,"diagnostics":[],"summary":{"name":"Example","app":"com.example.app","steps":1,"variables":[]}}"#,
        };
        let file = scenario_file();
        let mut arguments = vec!["scenario", "run", file.to_str().unwrap(), "--device", "ios:one"];
        arguments.extend(flag.into_iter().flat_map(|value| ["--evidence", value]));
        run(&fake, &arguments).await;
        assert_eq!(fake.harness.calls(), ["false", expected]);
        std::fs::remove_file(&file).unwrap();
    }
}

#[tokio::test]
async fn validate_names_the_applications_the_scenario_erases() {
    let fake = Fake {
        harness: Harness::new(),
        validation: r#"{"valid":true,"diagnostics":[],"summary":{"name":"Example","app":"com.example.app","steps":1,"erasesDataFor":["com.example.app"],"variables":[]}}"#,
    };
    let file = scenario_file();
    assert_eq!(run(&fake, &["scenario", "validate", file.to_str().unwrap()]).await, 0);
    assert!(fake.harness.output().contains(" This Scenario erases app data for com.example.app."));
    std::fs::remove_file(&file).unwrap();
}
