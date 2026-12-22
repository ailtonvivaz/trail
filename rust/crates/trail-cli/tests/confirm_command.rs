//! `--confirm`, on every command that needs it.

#[macro_use]
mod support;

use async_trait::async_trait;
use support::{Harness, parsed, run};
use trail_cli::environment::{DaemonEnvironment, LocationEnvironment};
use trail_client::{TrailCallConfirmation, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    LocationCoordinates, LocationMutation, LocationMutationResult, LocationPlace, ResponseMetadata,
    TrailProtocolVersion,
};

const DEVICE: &str = "ios-simulator:CONFIRM";

struct Fake {
    harness: Harness,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new().with_variable("TRAIL_DEVICE", DEVICE) }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

impl DaemonEnvironment for Fake {}

#[async_trait]
impl LocationEnvironment for Fake {
    async fn set_location(
        &self,
        device_id: &str,
        latitude: f64,
        longitude: f64,
        _place: Option<LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        let confirmed = TrailCallConfirmation::is_confirmed();
        self.harness.record(confirmed.to_string());
        if !confirmed {
            let error = TrailClientError::new(
                TrailClientErrorCode::ConfirmationRequired,
                "Confirmation is required: Simulates a location on this iPhone.",
            );
            return Err(error
                .correlation_id("01KCONFIRMCORRELATION")
                .detail("effect", "location.simulate")
                .detail("scope", "session")
                .detail("summary", "Simulates a location on this iPhone."));
        }
        Ok(LocationMutationResult {
            device_id: device_id.to_owned(),
            session_id: "session-confirm".to_owned(),
            generation: 1,
            mutation: LocationMutation::Set,
            coordinates: Some(LocationCoordinates::new(latitude, longitude).unwrap()),
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "corr-confirm".to_owned(),
            },
        })
    }
}

#[test]
fn confirm_parses_on_every_command_that_needs_a_confirmation_and_defaults_to_off() {
    let commands: [&[&str]; 11] = [
        &["location", "set", "--latitude", "1", "--longitude", "2"],
        &["location", "trip", "start", "00000000-0000-0000-0000-000000000001", "--mode", "car"],
        &["location", "trip", "start", "-23.55,-46.63", "--mode", "car"],
        &["clipboard", "write", "x"],
        &["accessibility", "set", "--key", "text-size", "--value", "large"],
        &["accessibility", "restore", "--from", "-"],
        &["accessibility", "restart-service"],
        &["screen-reader", "on"],
        &["screen-reader", "off"],
        &["app", "uninstall", "com.example.app"],
        &["app", "reset", "com.example.app"],
    ];
    for arguments in commands {
        let without = parsed(arguments).unwrap_or_else(|exit| panic!("{arguments:?}: {}", exit.stderr));
        assert!(without.contains("confirm: false"), "{arguments:?} must default to unconfirmed: {without}");
        let mut with = arguments.to_vec();
        with.push("--confirm");
        let with = parsed(&with).unwrap_or_else(|exit| panic!("{arguments:?}: {}", exit.stderr));
        assert!(with.contains("confirm: true"), "{arguments:?} must accept --confirm: {with}");
    }
}

#[tokio::test]
async fn a_confirmation_required_refusal_prints_the_effect_the_summary_and_the_confirm_hint() {
    let fake = Fake::new();
    assert_ne!(run(&fake, &["location", "set", "--latitude", "1", "--longitude", "2"]).await, 0);
    let text = fake.harness.errors();
    for expected in [
        "error [confirmation_required]",
        "effect: location.simulate",
        "summary: Simulates a location on this iPhone.",
        "--confirm",
        // The id that ties the error to the daemon's log.
        "correlationId: 01KCONFIRMCORRELATION",
    ] {
        assert!(text.contains(expected), "{expected}: {text}");
    }
    assert_eq!(fake.harness.calls(), ["false"]);
}

#[tokio::test]
async fn with_confirm_the_client_call_runs_confirmed() {
    let fake = Fake::new();
    let arguments = ["location", "set", "--latitude", "1", "--longitude", "2", "--confirm"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["true"]);
    assert_eq!(fake.harness.errors(), "");
}
