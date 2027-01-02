use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode};
use trail_ios_toolchain::{
    SimulatorCommandResult, SimulatorGuestProgram, SimulatorGuestProgramExecutor, SimulatorGuestProgramFailure,
    SimulatorGuestProgramRunning,
};

use super::support::*;
use crate::{RuntimeLaunchdJob, SimulatorLaunchdControl};

/// Answers from a table keyed by the last argument, by the last two, or by `bootstrap-batch`.
fn executor(failures: &'static [(&'static str, &'static str)]) -> Arc<ScriptedExecutor> {
    ScriptedExecutor::new(move |arguments| {
        let lookup = |key: &str| failures.iter().find(|(known, _)| *known == key).map(|(_, reason)| *reason);
        let last = arguments.last().unwrap();
        let is_batch = arguments.iter().any(|argument| argument == "bootstrap")
            && arguments.iter().filter(|argument| argument.ends_with(".plist")).count() > 1;
        let reason = lookup(last)
            .or_else(|| is_batch.then(|| lookup("bootstrap-batch")).flatten())
            .or_else(|| lookup(&arguments[arguments.len() - 2..].join(" ")));
        reason.map_or_else(|| succeeded(""), failed)
    })
}

fn control(executor: &Arc<ScriptedExecutor>) -> SimulatorLaunchdControl {
    SimulatorLaunchdControl::new("SIM-A", executor.clone())
}

fn job(label: &str, directory: &str) -> RuntimeLaunchdJob {
    RuntimeLaunchdJob {
        label: label.to_owned(),
        plist_path: format!("/runtime/System/Library/{directory}/{label}.plist"),
        directory: directory.to_owned(),
    }
}

fn jobs() -> Vec<RuntimeLaunchdJob> {
    vec![job("com.apple.PosterBoard", "LaunchAngels"), job("com.apple.chronod", "LaunchDaemons")]
}

fn two_labels() -> Vec<String> {
    strings(&["com.apple.apsd", "com.apple.triald"])
}

const LIST: &str =
    "PID\tStatus\tLabel\n62567\t0\tcom.apple.weatherd\n-\t78\tcom.apple.tipsd\n1\t0\tcom.apple.launchd\n";

#[test]
fn disabled_labels_come_from_print_disabled() {
    let output = "system/ = {\n\t\"com.apple.apsd\" => disabled\n\t\"com.apple.triald\" => true\n\t\"com.apple.akd\" => enabled\n}";

    assert_eq!(SimulatorLaunchdControl::parse_disabled(output), set(&["com.apple.apsd", "com.apple.triald"]));
}

#[test]
fn a_job_without_a_pid_is_not_running() {
    assert_eq!(SimulatorLaunchdControl::parse_running(LIST), set(&["com.apple.weatherd", "com.apple.launchd"]));
}

#[test]
fn host_pids_come_only_from_wanted_labels_with_a_pid() {
    let wanted = set(&["com.apple.weatherd", "com.apple.tipsd"]);

    assert_eq!(SimulatorLaunchdControl::parse_process_ids(LIST, &wanted), [62567].into());
}

#[test]
fn a_loaded_job_counts_whether_it_runs_or_not() {
    let output = "PID\tStatus\tLabel\n62567\t0\tcom.apple.weatherd\n-\t78\tcom.apple.tipsd";

    assert_eq!(SimulatorLaunchdControl::parse_loaded(output), set(&["com.apple.weatherd", "com.apple.tipsd"]));
}

#[tokio::test]
async fn booting_out_spends_one_call_per_label() {
    let executor = executor(&[]);

    let outcome = control(&executor).parallelism(4).bootout(&two_labels()).await;

    assert_eq!(outcome.succeeded, two_labels());
    assert_eq!(outcome.guest_call_count, 2);
    assert!(outcome.is_complete());
    let call = strings(&["simctl", "spawn", "SIM-A", "launchctl", "bootout", "system/com.apple.apsd"]);
    assert!(executor.arguments().contains(&call));
}

#[tokio::test]
async fn a_label_that_refuses_to_go_is_named() {
    let executor = executor(&[("system/com.apple.triald", "Boot-out failed: 3: No such process")]);

    let outcome = control(&executor).bootout(&two_labels()).await;

    assert_eq!(outcome.succeeded, strings(&["com.apple.apsd"]));
    assert_eq!(outcome.failures.len(), 1);
    assert_eq!(outcome.failures[0].target, "com.apple.triald");
    assert!(outcome.failures[0].reason.contains("No such process"));
    assert!(!outcome.is_complete());
}

#[tokio::test]
async fn enabling_spends_one_call_per_label() {
    let executor = executor(&[]);

    let outcome = control(&executor).enable(&two_labels()).await;

    assert_eq!(outcome.guest_call_count, 2);
    let calls = executor.arguments();
    assert!(calls.iter().all(|call| call.contains(&"enable".to_owned())));
    assert!(calls.contains(&strings(&["simctl", "spawn", "SIM-A", "launchctl", "enable", "system/com.apple.apsd"])));
}

/// CoreSimulator, when it starts every program but those about one label.
struct GuestWithout(&'static str);

#[async_trait]
impl SimulatorGuestProgramRunning for GuestWithout {
    async fn run(
        &self,
        program: &SimulatorGuestProgram,
        _: usize,
    ) -> Result<SimulatorCommandResult, SimulatorGuestProgramFailure> {
        if program.arguments.iter().any(|argument| argument.contains(self.0)) {
            let error = TrailError::new(TrailErrorCode::DeviceNotReady, "The program did not start.");
            return Err(SimulatorGuestProgramFailure::NotStarted(error));
        }
        Ok(succeeded(""))
    }
}

#[tokio::test]
async fn a_label_core_simulator_could_not_start_is_enabled_through_simctl() {
    let simctl = executor(&[]);
    let both = SimulatorGuestProgramExecutor::new(Arc::new(GuestWithout("com.apple.triald")), simctl.clone());

    let outcome = SimulatorLaunchdControl::new("SIM-A", Arc::new(both)).enable(&two_labels()).await;

    assert_eq!(outcome.succeeded, two_labels());
    assert!(outcome.is_complete());
    let call = strings(&["simctl", "spawn", "SIM-A", "launchctl", "enable", "system/com.apple.triald"]);
    assert_eq!(simctl.arguments(), vec![call]);
}

#[tokio::test]
async fn bootstrapping_a_whole_feature_is_one_call() {
    let executor = executor(&[]);

    let outcome = control(&executor).bootstrap(&jobs()).await;

    assert_eq!(outcome.guest_call_count, 1);
    assert_eq!(outcome.succeeded, strings(&["com.apple.PosterBoard", "com.apple.chronod"]));
    assert_eq!(
        executor.arguments(),
        vec![strings(&[
            "simctl",
            "spawn",
            "SIM-A",
            "launchctl",
            "bootstrap",
            "system",
            "/runtime/System/Library/LaunchAngels/com.apple.PosterBoard.plist",
            "/runtime/System/Library/LaunchDaemons/com.apple.chronod.plist",
        ])]
    );
}

#[tokio::test]
async fn a_refused_batch_falls_back_to_one_call_per_job() {
    let executor = executor(&[
        ("bootstrap-batch", "Bootstrap failed: 133: Multiple errors were returned"),
        ("/runtime/System/Library/LaunchDaemons/com.apple.chronod.plist", "No such file or directory"),
    ]);

    let outcome = control(&executor).bootstrap(&jobs()).await;

    assert_eq!(outcome.succeeded, strings(&["com.apple.PosterBoard"]));
    let targets: Vec<_> = outcome.failures.iter().map(|failure| failure.target.as_str()).collect();
    assert_eq!(targets, ["com.apple.chronod"]);
    assert_eq!(outcome.guest_call_count, 3);
}

#[tokio::test]
async fn nothing_to_do_costs_no_guest_calls() {
    let executor = executor(&[]);
    let control = control(&executor);

    assert_eq!(control.bootout(&[]).await.guest_call_count, 0);
    assert_eq!(control.enable(&[]).await.guest_call_count, 0);
    assert_eq!(control.bootstrap(&[]).await.guest_call_count, 0);
    assert!(executor.arguments().is_empty());
}

#[tokio::test]
async fn calls_in_flight_never_exceed_the_pool() {
    let executor = executor(&[]);
    let labels: Vec<String> = (0..20).map(|index| format!("com.apple.job{index}")).collect();

    control(&executor).parallelism(3).bootout(&labels).await;

    assert!(executor.peak_concurrency() <= 3);
    assert_eq!(executor.arguments().len(), 20);
}

#[tokio::test]
async fn a_guest_that_will_not_answer_is_an_error() {
    let executor = executor(&[("launchctl list", "Could not connect")]);

    assert!(control(&executor).running_labels().await.is_err());
}
