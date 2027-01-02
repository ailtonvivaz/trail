use std::collections::{BTreeSet, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use trail_device::{DeviceObservedState, SimulatorProfileCondition, SimulatorProfileConfig, SimulatorProfilePhase};

use super::support::*;
use crate::{
    SimulatorOverrideStore, SimulatorPowerStateReading, SimulatorSlimEnvironment, SimulatorSlimService,
    SimulatorSlimServiceOptions, SlimJournal, SlimJournalEntry, SlimJournalRecoveryOutcome,
};

const UDID: &str = "SIM-SLIM";
const RUNTIME: &str = "com.apple.CoreSimulator.SimRuntime.iOS-27-2";

struct StubPower(DeviceObservedState);

#[async_trait]
impl SimulatorPowerStateReading for StubPower {
    async fn observed_state(&self, _: &str) -> Option<DeviceObservedState> {
        Some(self.0)
    }
}

#[derive(Default)]
struct Guest {
    disabled: BTreeSet<String>,
    running: BTreeSet<String>,
    enabled: BTreeSet<String>,
}

/// A Simulator world on disk and in memory: a runtime root with three known jobs, a private
/// override-store root, a journal directory, and a guest that answers launchctl.
struct World {
    root: tempfile::TempDir,
    guest: Arc<Mutex<Guest>>,
    executor: Arc<ScriptedExecutor>,
    configuration: Arc<InMemoryProfileConfiguration>,
    service: SimulatorSlimService,
}

/// Slim, with push the one feature on: apsd stays, the hidden newsd and triald go.
fn push_on() -> SimulatorProfileConfig {
    config(true, &["push"])
}

struct Setup {
    runtime_build: &'static str,
    enable_fails: bool,
    power_state: DeviceObservedState,
}

impl Default for Setup {
    fn default() -> Self {
        Self { runtime_build: "24B114", enable_fails: false, power_state: DeviceObservedState::Started }
    }
}

fn world(config: SimulatorProfileConfig) -> World {
    world_with(config, Setup::default())
}

fn world_with(config: SimulatorProfileConfig, setup: Setup) -> World {
    let root = tempfile::tempdir().unwrap();
    let runtime_root = root.path().join("RuntimeRoot");
    for label in ["com.apple.apsd", "com.apple.newsd", "com.apple.triald"] {
        write_plist(
            &runtime_root.join("System/Library/LaunchDaemons").join(format!("{label}.plist")),
            dictionary([("Label", label.into())]),
        );
    }
    let guest = Arc::new(Mutex::new(Guest::default()));
    let launchd = guest.clone();
    let runtimes = serde_json::json!({"runtimes": [{
        "identifier": RUNTIME, "buildversion": setup.runtime_build, "version": "27.2", "isAvailable": true,
        "runtimeRoot": runtime_root.to_string_lossy(),
    }]})
    .to_string();
    let enable_fails = setup.enable_fails;
    let executor = ScriptedExecutor::new(move |arguments| {
        let mut guest = launchd.lock().unwrap();
        let has = |word: &str| arguments.iter().any(|argument| argument == word);
        let last = arguments.last().unwrap();
        let target = last.rsplit('/').next().unwrap().to_owned();
        if has("runtimes") {
            return succeeded(runtimes.clone());
        }
        if has("print-disabled") {
            return print_disabled(&guest.disabled);
        }
        if last == "list" {
            return launchctl_list(&guest.running);
        }
        if has("enable") {
            if enable_fails {
                return failed("Could not enable the service.");
            }
            guest.disabled.remove(&target);
            guest.enabled.insert(target);
        } else if has("bootout") {
            guest.running.remove(&target);
        }
        succeeded("")
    });
    let configuration = InMemoryProfileConfiguration::new(config);
    let devices = root.path().join("devices");
    let options = SimulatorSlimServiceOptions {
        override_store_root: root.path().join("var-tmp"),
        device_data_directory: Arc::new(move |udid| devices.join(udid)),
        ..Default::default()
    };
    let service = SimulatorSlimService::new(
        configuration.clone(),
        root.path().join("data"),
        executor.clone(),
        Arc::new(StubPower(setup.power_state)),
        options,
    );
    World { root, guest, executor, configuration, service }
}

impl World {
    fn store(&self) -> SimulatorOverrideStore {
        SimulatorOverrideStore::with_root(UDID, self.root.path().join("var-tmp"))
    }

    fn journal(&self) -> SlimJournal {
        SlimJournal::new(self.data_directory())
    }

    fn data_directory(&self) -> PathBuf {
        self.root.path().join("data")
    }

    fn seed_store(&self, label: &str, off: bool) {
        write_plist(&self.store().file(), dictionary([(label, off.into())]));
    }

    fn set_disabled(&self, labels: &[&str]) {
        self.guest.lock().unwrap().disabled = set(labels);
    }

    fn set_running(&self, labels: &[&str]) {
        self.guest.lock().unwrap().running = set(labels);
    }

    fn enabled(&self) -> Vec<String> {
        self.guest.lock().unwrap().enabled.iter().cloned().collect()
    }

    fn running(&self) -> Vec<String> {
        self.guest.lock().unwrap().running.iter().cloned().collect()
    }

    fn journal_an_unfinished_boot(&self) {
        let mutation = self.store().disable(["com.apple.newsd"]).unwrap();
        self.journal().record(SlimJournalEntry::new(UDID, "24B114", mutation)).unwrap();
    }
}

fn booleans(values: &[(&str, bool)]) -> std::collections::BTreeMap<String, bool> {
    values.iter().map(|(label, off)| ((*label).to_owned(), *off)).collect()
}

const HIDDEN: [&str; 2] = ["com.apple.newsd", "com.apple.triald"];

#[tokio::test]
async fn with_slim_off_the_simulator_is_not_touched() {
    let world = world(config(false, &[]));

    assert!(world.service.prepare_slim_boot(UDID, RUNTIME).await.is_none());
    assert!(!world.store().exists());
    assert!(world.journal().entries().is_empty());
    assert!(world.executor.arguments().is_empty());
}

#[tokio::test]
async fn a_slim_boot_writes_the_store_and_journals_it() {
    let world = world(push_on());

    let plan = world.service.prepare_slim_boot(UDID, RUNTIME).await.unwrap();

    assert_eq!(plan.resolution.desired_disabled_labels, strings(&HIDDEN));
    assert_eq!(world.store().read().unwrap(), booleans(&[(HIDDEN[0], true), (HIDDEN[1], true)]));
    assert_eq!(world.journal().entry(UDID).unwrap().mutation.disabled_labels, strings(&HIDDEN));
}

#[tokio::test]
async fn writing_the_store_is_quicker_than_the_boot() {
    let world = world(push_on());

    let started = Instant::now();
    world.service.prepare_slim_boot(UDID, RUNTIME).await.unwrap();

    assert!(started.elapsed() < Duration::from_millis(200));
}

#[tokio::test]
async fn after_the_boot_nothing_is_left_behind() {
    let world = world(push_on());
    let plan = world.service.prepare_slim_boot(UDID, RUNTIME).await.unwrap();
    world.set_disabled(&HIDDEN);

    let state = world.service.complete_slim_boot(&plan).await;
    world.service.await_undo(UDID).await;

    assert_eq!(state.condition, SimulatorProfileCondition::Slim);
    assert_eq!(state.effective_disabled, strings(&HIDDEN));
    assert_eq!(world.enabled(), strings(&HIDDEN));
    assert!(world.journal().entries().is_empty());
}

#[tokio::test]
async fn a_feature_changed_after_the_undo_is_judged_by_what_runs() {
    let world = world(config(true, &[]));
    let plan = world.service.prepare_slim_boot(UDID, RUNTIME).await.unwrap();
    world.set_disabled(&["com.apple.apsd", HIDDEN[0], HIDDEN[1]]);
    world.service.complete_slim_boot(&plan).await;
    world.service.await_undo(UDID).await;
    world.set_disabled(&[]);
    world.set_running(&[]);

    let state = world.service.enable_feature(feature("push"), UDID, RUNTIME, "test").await.unwrap();

    assert_eq!(state.condition, SimulatorProfileCondition::Slim);
    assert_eq!(state.effective_disabled, strings(&HIDDEN));
    assert!(state.lost.is_empty());
    assert_eq!(state.phase, Some(SimulatorProfilePhase::Boot));
}

#[tokio::test]
async fn a_guest_gone_mid_undo_leaves_the_store_clean() {
    let setup = Setup { enable_fails: true, power_state: DeviceObservedState::Stopped, ..Default::default() };
    let world = world_with(push_on(), setup);
    let plan = world.service.prepare_slim_boot(UDID, RUNTIME).await.unwrap();
    world.set_disabled(&HIDDEN);

    world.service.complete_slim_boot(&plan).await;
    world.service.await_undo(UDID).await;

    assert!(world.store().read().unwrap().is_empty());
    assert!(world.journal().entries().is_empty());
}

#[tokio::test]
async fn an_unvalidated_runtime_boots_stock() {
    let world = world_with(push_on(), Setup { runtime_build: "25A1", ..Default::default() });

    assert!(world.service.prepare_slim_boot(UDID, RUNTIME).await.is_none());
    assert_eq!(world.service.state(UDID).unwrap().condition, SimulatorProfileCondition::UnsupportedRuntime);
    assert!(!world.store().exists());
}

#[tokio::test]
async fn a_running_device_on_an_unvalidated_runtime_is_left_alone_and_says_so() {
    for known_as_stock in [false, true] {
        let world = world_with(push_on(), Setup { runtime_build: "25A1", ..Default::default() });
        world.set_running(&HIDDEN);
        if known_as_stock {
            world.service.restore_stock(UDID, RUNTIME).await.unwrap();
        }

        assert!(world.service.slim_running_device(UDID, RUNTIME).await.is_none());

        let state = world.service.state(UDID).unwrap();
        assert_eq!(state.condition, SimulatorProfileCondition::UnsupportedRuntime, "stock before: {known_as_stock}");
        assert_eq!(state.runtime_build, "25A1");
        assert_eq!(world.running(), strings(&HIDDEN));
    }
}

#[tokio::test]
async fn foreign_overrides_are_left_alone() {
    let world = world(push_on());
    world.seed_store("com.apple.sleepd", true);

    assert!(world.service.prepare_slim_boot(UDID, RUNTIME).await.is_none());
    assert_eq!(world.service.state(UDID).unwrap().condition, SimulatorProfileCondition::ForeignOverrides);
    assert_eq!(world.store().read().unwrap(), booleans(&[("com.apple.sleepd", true)]));
    assert!(world.journal().entries().is_empty());
}

#[tokio::test]
async fn a_running_device_is_slimmed_writing_nothing() {
    let world = world(push_on());
    world.set_running(&[HIDDEN[0], HIDDEN[1], "com.apple.apsd"]);

    let state = world.service.slim_running_device(UDID, RUNTIME).await.unwrap();

    assert_eq!(state.condition, SimulatorProfileCondition::Slim);
    assert_eq!(state.phase, Some(SimulatorProfilePhase::Live));
    assert_eq!(world.running(), strings(&["com.apple.apsd"]));
    assert!(!world.store().exists());
    assert!(world.journal().entries().is_empty());
}

#[tokio::test]
async fn an_unfinished_boot_is_undone_in_the_guest() {
    let world = world(push_on());
    world.journal_an_unfinished_boot();

    let recoveries = world.service.recover_pending_slim_boots().await;

    let outcomes: Vec<_> = recoveries.iter().map(|recovery| recovery.outcome).collect();
    assert_eq!(outcomes, [SlimJournalRecoveryOutcome::EnabledInRunningGuest]);
    assert_eq!(world.enabled(), strings(&["com.apple.newsd"]));
    assert!(world.journal().entries().is_empty());
}

#[tokio::test]
async fn with_the_device_down_the_store_is_cleaned() {
    let world = world_with(push_on(), Setup { power_state: DeviceObservedState::Stopped, ..Default::default() });
    world.seed_store("com.apple.companionappd", false);
    world.journal_an_unfinished_boot();

    let recoveries = world.service.recover_pending_slim_boots().await;

    let outcomes: Vec<_> = recoveries.iter().map(|recovery| recovery.outcome).collect();
    assert_eq!(outcomes, [SlimJournalRecoveryOutcome::RevertedInStore]);
    assert_eq!(world.store().read().unwrap(), booleans(&[("com.apple.companionappd", false)]));
    assert!(world.journal().entries().is_empty());
}

#[tokio::test]
async fn a_failed_recovery_stays_journaled() {
    let world = world_with(push_on(), Setup { enable_fails: true, ..Default::default() });
    world.journal_an_unfinished_boot();

    let recoveries = world.service.recover_pending_slim_boots().await;

    let outcomes: Vec<_> = recoveries.iter().map(|recovery| recovery.outcome).collect();
    assert_eq!(outcomes, [SlimJournalRecoveryOutcome::Failed]);
    assert_eq!(world.journal().entries().len(), 1);
}

#[tokio::test]
async fn the_first_service_turned_off_on_a_stock_device_leaves_the_others_on() {
    let world = world(config(false, &[]));
    world.set_running(&["com.apple.apsd", HIDDEN[0], HIDDEN[1]]);

    world.service.disable_feature(feature("wallpaper"), UDID, RUNTIME, "user").await.unwrap();

    let settings = world.configuration.current(UDID);
    assert!(settings.is_slim_enabled);
    assert!(settings.enabled_features.contains(&feature("push")));
    assert!(!settings.enabled_features.contains(&feature("wallpaper")));
    assert_eq!(world.running(), strings(&["com.apple.apsd"]));
}

#[tokio::test]
async fn all_off_then_all_on_keeps_hidden_ones_off() {
    let world = world(push_on());
    world.set_running(&["com.apple.apsd"]);

    world.service.set_all_features(false, UDID, RUNTIME, "user").await.unwrap();
    assert!(world.running().is_empty());

    world.service.set_all_features(true, UDID, RUNTIME, "user").await.unwrap();
    let bootstrapped: Vec<String> = world
        .executor
        .arguments()
        .into_iter()
        .filter(|call| call.contains(&"bootstrap".to_owned()))
        .flatten()
        .collect();
    assert!(bootstrapped.iter().any(|argument| argument.ends_with("com.apple.apsd.plist")));
    assert!(!bootstrapped.iter().any(|argument| argument.ends_with("com.apple.triald.plist")));
    let settings = world.configuration.current(UDID);
    assert!(settings.enabled_features.contains(&feature("wallpaper")));
    assert!(!settings.enabled_features.contains(&feature("telemetry-diagnostics")));
}

#[tokio::test]
async fn a_down_device_only_keeps_the_choice() {
    let world = world_with(push_on(), Setup { power_state: DeviceObservedState::Stopped, ..Default::default() });

    world.service.set_all_features(false, UDID, RUNTIME, "user").await.unwrap();

    assert!(world.executor.arguments().iter().all(|call| !call.contains(&"spawn".to_owned())));
    let settings = world.configuration.current(UDID);
    assert!(settings.enabled_features.is_subset(&settings.disabled_features));
}

#[tokio::test]
async fn a_hidden_service_is_never_turned_on() {
    let world = world(push_on());

    let result = world.service.enable_feature(feature("telemetry-diagnostics"), UDID, RUNTIME, "agent").await;

    assert!(result.is_err());
}

#[tokio::test]
async fn turning_the_wallpaper_on_keeps_the_gallery() {
    let world = world_with(push_on(), Setup { power_state: DeviceObservedState::Stopped, ..Default::default() });
    assert!(!world.configuration.current(UDID).keeps_wallpaper_gallery());

    world.service.enable_feature(feature("wallpaper"), UDID, RUNTIME, "user").await.unwrap();

    assert!(world.configuration.current(UDID).keeps_wallpaper_gallery());
}

#[tokio::test]
async fn recovery_on_a_clean_journal_is_free() {
    let world = world(push_on());

    assert!(world.service.recover_pending_slim_boots().await.is_empty());
    assert!(world.executor.arguments().is_empty());
}

#[test]
fn the_environment_can_turn_slimming_off() {
    let seed = |value: &str| {
        let environment = HashMap::from([("TRAIL_SIMULATOR_SLIM".to_owned(), value.to_owned())]);
        SimulatorSlimEnvironment::seed_config(&environment)
    };

    assert!(SimulatorSlimEnvironment::seed_config(&HashMap::new()).is_slim_enabled);
    assert!(!seed("off").is_slim_enabled);
    for on in ["on", "lean", "minimal"] {
        assert_eq!(seed(on), config(true, &[]));
    }
    assert!(seed("leen").is_slim_enabled);
    assert!(!seed("stock").is_slim_enabled);
}
