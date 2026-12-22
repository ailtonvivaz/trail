//! `trail accessibility restart-service`.

#[macro_use]
mod support;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::{TrailCallConfirmation, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{AccessibilityServiceRestartResult, ResponseMetadata, TrailProtocolVersion};

struct Fake {
    harness: Harness,
    recovered: bool,
    failure: Option<TrailClientError>,
}

impl Fake {
    fn new() -> Self {
        Self {
            harness: Harness::new().with_variable("TRAIL_DEVICE", "ios-device:PHONE"),
            recovered: true,
            failure: None,
        }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn restart_accessibility_service(
        &self,
        device_id: &str,
    ) -> TrailClientResult<AccessibilityServiceRestartResult> {
        let confirmed = TrailCallConfirmation::is_confirmed();
        self.harness.record(format!("{device_id} {confirmed}"));
        if let Some(failure) = &self.failure {
            return Err(failure.clone());
        }
        if !confirmed {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ConfirmationRequired,
                "Confirmation is required: kills the accessibility daemon.",
            )
            .detail("effect", "accessibility.service.restart")
            .detail("scope", "session")
            .detail("summary", "Kills the iPhone's accessibility daemon."));
        }
        Ok(AccessibilityServiceRestartResult {
            device_id: device_id.to_owned(),
            session_id: "session-restart".to_owned(),
            generation: 1,
            recovered: self.recovered,
            elapsed_milliseconds: 1_200,
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "corr-restart".to_owned(),
            },
        })
    }
}

#[tokio::test]
async fn without_confirm_the_refusal_prints_the_effect_and_the_confirm_hint_and_nothing_ran() {
    let fake = Fake::new();
    assert_ne!(run(&fake, &["accessibility", "restart-service"]).await, 0);
    assert_eq!(fake.harness.calls(), ["ios-device:PHONE false"]);
    let errors = fake.harness.errors();
    for expected in ["error [confirmation_required]", "effect: accessibility.service.restart", "--confirm"] {
        assert!(errors.contains(expected), "{expected}: {errors}");
    }
}

#[tokio::test]
async fn confirm_runs_the_restart_confirmed_and_prints_what_came_of_it() {
    let fake = Fake::new();
    let arguments = ["accessibility", "restart-service", "--confirm"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["ios-device:PHONE true"]);
    let output = fake.harness.output();
    assert!(output.contains("answering again after 1200 ms"), "{output}");
}

#[tokio::test]
async fn json_emits_the_stable_envelope_with_recovered_and_elapsed_milliseconds() {
    let fake = Fake { recovered: false, ..Fake::new() };
    let arguments = ["accessibility", "restart-service", "--confirm", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    for expected in
        ["\"command\":\"accessibility.restart-service\"", "\"recovered\":false", "\"elapsedMilliseconds\":1200"]
    {
        assert!(output.contains(expected), "{expected}: {output}");
    }
}

#[tokio::test]
async fn a_device_without_the_service_fails_with_the_daemons_capability_error() {
    let failure = TrailClientError::new(TrailClientErrorCode::CapabilityUnavailable, "No service.");
    let fake = Fake { failure: Some(failure), ..Fake::new() };
    assert_ne!(run(&fake, &["accessibility", "restart-service", "--confirm", "--json"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("capability_unavailable"), "{output}");
}
