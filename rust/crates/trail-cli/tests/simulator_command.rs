//! `trail simulator`: services, slimming and measurement.

use crate::support;

use async_trait::async_trait;
use support::{Harness, parsed, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    Timestamp, TrailSimulatorApplicationFeatureEvidence, TrailSimulatorApplicationFeatures, TrailSimulatorFeature,
    TrailSimulatorFeatureEnablement, TrailSimulatorFeatureNotice, TrailSimulatorFeatureNoticeOrigin,
    TrailSimulatorHomeLayout, TrailSimulatorHomeLayoutChange, TrailSimulatorMeasurement, TrailSimulatorProcess,
    TrailSimulatorProfile, TrailSimulatorProfileCatalog, TrailSimulatorProfileChange, TrailSimulatorProfileCondition,
    TrailSimulatorProfilePhase, TrailSimulatorProfileSettings, TrailSimulatorProfileState,
};

struct SimulatorBackend {
    harness: Harness,
    profile: TrailSimulatorProfile,
    measurement: Option<TrailSimulatorMeasurement>,
}

impl SimulatorBackend {
    fn new(profile: TrailSimulatorProfile) -> Self {
        Self { harness: Harness::new(), profile, measurement: None }
    }
}

#[async_trait]
impl DaemonEnvironment for SimulatorBackend {
    async fn simulator_profile_catalog(&self) -> TrailClientResult<TrailSimulatorProfileCatalog> {
        Ok(catalog())
    }

    async fn simulator_profile(
        &self,
        _device_id: Option<&str>,
        _bundle_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        Ok(self.profile.clone())
    }

    async fn change_simulator_profile(
        &self,
        _change: TrailSimulatorProfileChange,
        _device_id: Option<&str>,
    ) -> TrailClientResult<TrailSimulatorProfile> {
        Ok(self.profile.clone())
    }

    async fn measure_simulator_profile(
        &self,
        _device_id: &str,
        _top_count: i64,
    ) -> TrailClientResult<TrailSimulatorMeasurement> {
        Ok(self.measurement.clone().unwrap())
    }
}

command_environment!(SimulatorBackend);
unused_families!(SimulatorBackend:
    ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment,
    RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn feature(id: &str, group: &str, requires: &[&str], label: &str) -> TrailSimulatorFeature {
    TrailSimulatorFeature {
        id: id.to_owned(),
        group: group.to_owned(),
        requires: requires.iter().map(|value| (*value).to_owned()).collect(),
        labels: vec![label.to_owned()],
        hidden: false,
        absence_proves: false,
        is_device_feature: false,
    }
}

fn catalog() -> TrailSimulatorProfileCatalog {
    TrailSimulatorProfileCatalog {
        version: 1,
        validated_runtime_builds: vec!["24B114".to_owned()],
        features: vec![
            feature("photos-library", "media", &[], "com.apple.assetsd"),
            feature("widgets-live-activities", "home-screen", &["wallpaper"], "com.apple.chronod"),
        ],
    }
}

fn settings(slim_enabled: bool, enabled: &[&str]) -> TrailSimulatorProfileSettings {
    TrailSimulatorProfileSettings {
        slim_enabled,
        enabled_features: enabled.iter().map(|value| (*value).to_owned()).collect(),
        disabled_features: Vec::new(),
        keep_labels: Vec::new(),
    }
}

fn profile(
    state: Option<TrailSimulatorProfileState>,
    notices: Vec<TrailSimulatorFeatureNotice>,
) -> TrailSimulatorProfile {
    TrailSimulatorProfile {
        slim_enabled: true,
        device_id: Some("ios:one".to_owned()),
        settings: Some(settings(true, &["photos-library"])),
        state,
        notices,
        home_layout: None,
        application: None,
    }
}

fn state(
    condition: TrailSimulatorProfileCondition,
    phase: TrailSimulatorProfilePhase,
    effective_disabled: usize,
) -> TrailSimulatorProfileState {
    TrailSimulatorProfileState {
        condition,
        phase: Some(phase),
        desired_disabled: Vec::new(),
        effective_disabled: (0..effective_disabled).map(|index| format!("com.apple.job{index}")).collect(),
        lost: Vec::new(),
        running_but_disabled: Vec::new(),
        missing_in_runtime: Vec::new(),
        live_enabled_features: Vec::new(),
        catalog_version: 1,
        runtime_build: "24B114".to_owned(),
    }
}

fn raised() -> Timestamp {
    Timestamp::from_unix_seconds(1_790_000_000).unwrap()
}

/// What `simulator services list` prints for `profile`.
async fn listing(profile: TrailSimulatorProfile, arguments: &[&str]) -> String {
    let backend = SimulatorBackend::new(profile);
    let mut command = vec!["simulator", "services", "list", "--device", "ios:one"];
    command.extend_from_slice(arguments);
    assert_eq!(run(&backend, &command).await, 0, "{}", backend.harness.errors());
    backend.harness.output()
}

/// What a home screen command prints when the profile it leaves has `layout`.
async fn home_screen(layout: TrailSimulatorHomeLayout) -> String {
    let mut changed = profile(None, Vec::new());
    changed.home_layout = Some(layout);
    let backend = SimulatorBackend::new(changed);
    let arguments = ["simulator", "services", "clear-widgets", "--device", "ios:one"];
    assert_eq!(run(&backend, &arguments).await, 0, "{}", backend.harness.errors());
    backend.harness.output()
}

fn layout(
    apple_widgets: i64,
    pending: Option<TrailSimulatorHomeLayoutChange>,
    can_restore: bool,
) -> TrailSimulatorHomeLayout {
    TrailSimulatorHomeLayout {
        apple_widgets: Some(apple_widgets),
        pending,
        can_restore,
        apple_widgets_footprint_bytes: None,
    }
}

async fn measured(measurement: TrailSimulatorMeasurement) -> String {
    let mut backend = SimulatorBackend::new(profile(None, Vec::new()));
    backend.measurement = Some(measurement);
    assert_eq!(run(&backend, &["simulator", "measure", "--device", "ios:one"]).await, 0);
    backend.harness.output()
}

#[test]
fn every_simulator_services_operation_has_its_own_command() {
    assert_eq!(
        parsed(&["simulator", "services", "list", "--device", "ios:one", "--json"]).unwrap(),
        r#"ServicesListCommand { device: Some("ios:one"), app: None, json: true }"#
    );
    let enable = parsed(&["simulator", "services", "enable", "photos-library", "--reason", "action:addmedia"]).unwrap();
    assert!(enable.starts_with(r#"ServicesEnableCommand { feature: Some("photos-library"),"#), "{enable}");
    assert!(enable.contains(r#"reason: "action:addmedia""#), "{enable}");

    for (arguments, command) in [
        (&["simulator", "services", "disable", "widgets-live-activities"][..], "ServicesDisableCommand "),
        (&["simulator", "services", "reset"][..], "ServicesResetCommand "),
        (&["simulator", "services", "on"][..], "ServicesOnCommand "),
        (&["simulator", "services", "off"][..], "ServicesOffCommand "),
        (&["simulator", "slim-now"][..], "SlimNowCommand "),
        (&["simulator", "services", "clear-widgets"][..], "ServicesClearWidgetsCommand "),
        (&["simulator", "services", "restore-home"][..], "ServicesRestoreHomeCommand "),
        (&["simulator", "measure", "--top", "5"][..], "MeasureCommand "),
    ] {
        let parsed = parsed(arguments).unwrap();
        assert!(parsed.starts_with(command), "{parsed}");
    }
}

#[tokio::test]
async fn the_listing_names_the_profile_what_is_running_and_what_is_off() {
    let running = state(TrailSimulatorProfileCondition::Slim, TrailSimulatorProfilePhase::Boot, 126);
    let text = listing(profile(Some(running), Vec::new()), &[]).await;

    assert!(text.contains("Simulators: slim, catalog v1"));
    assert!(text.contains("Device ios:one:"));
    assert!(text.contains("running: slim (boot)"));
    assert!(text.contains("services off: 126"));
    assert!(text.contains("[off] widgets-live-activities"));
    assert!(text.contains("[on ] photos-library"));
}

#[tokio::test]
async fn naming_an_app_groups_the_services_by_what_its_bundle_declares() {
    let mut grouped = profile(None, Vec::new());
    grouped.settings = Some(settings(true, &[]));
    grouped.application = Some(TrailSimulatorApplicationFeatures {
        bundle_id: "com.example.app".to_owned(),
        features: vec![TrailSimulatorApplicationFeatureEvidence {
            feature: "widgets-live-activities".to_owned(),
            evidence: "com.apple.widgetkit-extension".to_owned(),
        }],
    });

    let text = listing(grouped, &["--app", "com.example.app"]).await;

    assert!(text.contains(
        "com.example.app declares:\n  [off] widgets-live-activities  (1 services)  declares com.apple.widgetkit-extension"
    ));
    assert!(text.contains("com.example.app may use (nothing in the bundle says):\n  [off] photos-library"));
}

#[tokio::test]
async fn apples_widgets_say_what_they_hold_and_a_waiting_change_says_how_to_take_it_back() {
    let mut held = layout(9, None, false);
    held.apple_widgets_footprint_bytes = Some(400 * 1_048_576);
    let counted = home_screen(held).await;
    let waiting = home_screen(layout(9, Some(TrailSimulatorHomeLayoutChange::ClearAppleWidgets), false)).await;

    assert!(counted.contains("9 Apple widgets, holding 400 MB now"), "{counted}");
    assert!(waiting.contains("trail simulator services cancel-home"), "{waiting}");
}

#[tokio::test]
async fn a_feature_someone_turned_on_says_who_and_why() {
    let mut running = state(TrailSimulatorProfileCondition::Slim, TrailSimulatorProfilePhase::Live, 10);
    running.live_enabled_features = vec![TrailSimulatorFeatureEnablement {
        feature: "photos-library".to_owned(),
        reason: "action:addmedia".to_owned(),
        decided_at: raised(),
    }];

    let text = listing(profile(Some(running), Vec::new()), &[]).await;

    assert!(text.contains("photos-library: on, because action:addmedia"));
}

#[tokio::test]
async fn a_profile_that_did_not_take_is_never_printed_as_slim() {
    let mut running = state(TrailSimulatorProfileCondition::Ineffective, TrailSimulatorProfilePhase::Boot, 100);
    running.lost = vec!["com.apple.companionappd".to_owned()];
    running.running_but_disabled = vec!["com.apple.siriknowledged".to_owned()];

    let text = listing(profile(Some(running), Vec::new()), &[]).await;

    assert!(text.contains("running: ineffective"));
    assert!(text.contains("not honored by the guest: com.apple.companionappd"));
    assert!(text.contains("disabled but still alive: com.apple.siriknowledged"));
}

#[tokio::test]
async fn a_pending_offer_prints_what_to_run_to_accept_it() {
    let notice = TrailSimulatorFeatureNotice {
        feature: "photos-library".to_owned(),
        origin: TrailSimulatorFeatureNoticeOrigin::Action,
        bundle_id: None,
        evidence: "add-media".to_owned(),
        raised_at: raised(),
    };

    let text = listing(profile(None, vec![notice]), &[]).await;

    assert!(text.contains("add-media did not run"));
    assert!(text.contains("trail simulator services enable photos-library"));
}

#[tokio::test]
async fn an_apps_offer_names_the_app_and_what_in_it_said_so() {
    let notice = TrailSimulatorFeatureNotice {
        feature: "widgets-live-activities".to_owned(),
        origin: TrailSimulatorFeatureNoticeOrigin::Application,
        bundle_id: Some("com.example.app".to_owned()),
        evidence: "NSSupportsLiveActivities".to_owned(),
        raised_at: raised(),
    };

    let text = listing(profile(None, vec![notice]), &[]).await;
    let line = text.lines().find(|line| line.starts_with("  ! ")).unwrap();

    assert!(line.contains("com.example.app"));
    assert!(line.contains("NSSupportsLiveActivities"));
    assert!(line.contains("trail simulator services enable widgets-live-activities"));
}

#[tokio::test]
async fn a_stock_simulator_lists_every_feature_as_on() {
    let mut stock = profile(None, Vec::new());
    stock.slim_enabled = false;
    stock.settings = Some(settings(false, &[]));

    let text = listing(stock, &[]).await;

    assert!(!text.contains("[off]"));
    assert!(text.contains("Simulators: stock"));
}

#[tokio::test]
async fn a_build_trail_has_not_verified_lists_every_feature_as_on_and_says_why() {
    let mut untouched = state(TrailSimulatorProfileCondition::UnsupportedRuntime, TrailSimulatorProfilePhase::Boot, 0);
    untouched.phase = None;
    untouched.runtime_build = "25A1".to_owned();

    let text = listing(profile(Some(untouched), Vec::new()), &[]).await;

    assert!(!text.contains("[off]"), "{text}");
    assert!(text.contains("services: all on, Trail has not verified this list on iOS build 25A1 yet"), "{text}");
}

#[tokio::test]
async fn apple_widgets_on_the_home_screen_are_offered_never_cleared_by_themselves() {
    let text = home_screen(layout(7, None, false)).await;

    assert!(text.contains("7 Apple widgets"), "{text}");
    assert!(text.contains("trail simulator services clear-widgets"), "{text}");
}

#[tokio::test]
async fn a_requested_clear_says_when_it_lands_and_a_cleared_screen_says_how_to_undo() {
    let pending = home_screen(layout(7, Some(TrailSimulatorHomeLayoutChange::ClearAppleWidgets), false)).await;
    let cleared = home_screen(layout(0, None, true)).await;
    let nothing = home_screen(layout(0, None, false)).await;

    assert!(pending.contains("next boot"), "{pending}");
    assert!(cleared.contains("trail simulator services restore-home"), "{cleared}");
    assert_eq!(nothing, "ios:one: home screen unchanged.\n");
}

#[tokio::test]
async fn a_measurement_reads_in_processes_and_megabytes_with_the_hosts_own_pressure() {
    let text = measured(TrailSimulatorMeasurement {
        device_id: "ios:one".to_owned(),
        booted: true,
        process_count: Some(112),
        physical_footprint_bytes: Some(3_221_225_472),
        heaviest: vec![TrailSimulatorProcess {
            pid: 42,
            name: "SpringBoard".to_owned(),
            physical_footprint_bytes: 199_229_440,
        }],
        host_load_average_1m: 42.68,
        host_swap_used_bytes: 7_516_192_768,
    })
    .await;

    assert!(text.contains("ios:one: 112 processes, 3072 MB."));
    assert!(text.contains("Host load 42.7, swap 7168 MB."));
    assert!(text.contains("SpringBoard: 190 MB"));
}

#[tokio::test]
async fn a_simulator_that_is_not_booted_says_so_instead_of_reading_as_free() {
    let text = measured(TrailSimulatorMeasurement {
        device_id: "ios:one".to_owned(),
        booted: false,
        process_count: None,
        physical_footprint_bytes: None,
        heaviest: Vec::new(),
        host_load_average_1m: 3.5,
        host_swap_used_bytes: 0,
    })
    .await;

    assert!(text.contains("is not booted"));
    assert!(!text.contains("0 processes"));
}
