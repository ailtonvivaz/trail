use std::sync::{Arc, Mutex};

use trail_device::{SimulatorProfileCondition, SimulatorProfilePhase, SimulatorProfileState};

use super::support::*;
use crate::{SimulatorLaunchdControl, SimulatorProfileReconciler};

/// A `launchd_sim` whose disabled set and process list the test chooses.
fn guest(disabled: &[&str], running: &[&str], bootout_removes: bool, reads_fail: bool) -> Arc<ScriptedExecutor> {
    let disabled = set(disabled);
    let running = Mutex::new(set(running));
    ScriptedExecutor::new(move |arguments| {
        let has = |word: &str| arguments.iter().any(|argument| argument == word);
        let last = arguments.last().unwrap();
        if (has("print-disabled") || last == "list") && reads_fail {
            return failed("Could not connect to the Simulator.");
        }
        if has("print-disabled") {
            return print_disabled(&disabled);
        }
        if last == "list" {
            return launchctl_list(&*running.lock().unwrap());
        }
        if has("bootout") && bootout_removes {
            running.lock().unwrap().remove(last.rsplit('/').next().unwrap());
        }
        succeeded("")
    })
}

fn bootouts(guest: &ScriptedExecutor) -> usize {
    guest.arguments().iter().filter(|call| call.contains(&"bootout".to_owned())).count()
}

async fn reconcile(
    guest: &Arc<ScriptedExecutor>,
    desired: &[&str],
    phase: SimulatorProfilePhase,
    missing: &[&str],
) -> SimulatorProfileState {
    SimulatorProfileReconciler::new(SimulatorLaunchdControl::new("SIM-A", guest.clone()))
        .settle(Vec::new())
        .reconcile(&set(desired), phase, strings(missing), 1, "24B114")
        .await
}

#[tokio::test]
async fn a_boot_the_guest_honored_reports_slim() {
    let guest = guest(&["com.apple.apsd", "com.apple.triald"], &["com.apple.SpringBoard"], true, false);

    let state =
        reconcile(&guest, &["com.apple.apsd", "com.apple.triald"], SimulatorProfilePhase::Boot, &[]).await;

    assert_eq!(state.condition, SimulatorProfileCondition::Slim);
    assert_eq!(state.effective_disabled, strings(&["com.apple.apsd", "com.apple.triald"]));
    assert!(state.lost.is_empty() && state.running_but_disabled.is_empty());
}

#[tokio::test]
async fn an_override_the_first_boot_setup_wrote_back_is_lost() {
    let guest = guest(&["com.apple.apsd"], &[], true, false);

    let desired = ["com.apple.apsd", "com.apple.companionappd"];
    let state = reconcile(&guest, &desired, SimulatorProfilePhase::Boot, &[]).await;

    assert_eq!(state.condition, SimulatorProfileCondition::Ineffective);
    assert_eq!(state.lost, strings(&["com.apple.companionappd"]));
    assert_eq!(state.effective_disabled, strings(&["com.apple.apsd"]));
}

#[tokio::test]
async fn a_live_slim_proves_itself_by_absent_processes() {
    let guest = guest(&[], &["com.apple.SpringBoard"], true, false);

    let state = reconcile(&guest, &["com.apple.apsd"], SimulatorProfilePhase::Live, &[]).await;

    assert_eq!(state.condition, SimulatorProfileCondition::Slim);
    assert_eq!(state.phase, Some(SimulatorProfilePhase::Live));
    assert!(state.lost.is_empty());
}

#[tokio::test]
async fn a_disabled_job_still_alive_is_chased() {
    let job = ["com.apple.siriknowledged"];
    let guest = guest(&job, &job, true, false);

    let state = reconcile(&guest, &job, SimulatorProfilePhase::Boot, &[]).await;

    assert_eq!(state.condition, SimulatorProfileCondition::Slim);
    assert!(state.running_but_disabled.is_empty());
    assert_eq!(bootouts(&guest), 1);
}

#[tokio::test]
async fn a_job_that_outlives_its_retries_is_reported() {
    let job = ["com.apple.siriknowledged"];
    let guest = guest(&job, &job, false, false);

    let state = reconcile(&guest, &job, SimulatorProfilePhase::Boot, &[]).await;

    assert_eq!(state.condition, SimulatorProfileCondition::Ineffective);
    assert_eq!(state.running_but_disabled, strings(&job));
    assert_eq!(bootouts(&guest), 2);
}

#[tokio::test]
async fn asking_for_nothing_is_stock_and_costs_no_guest_calls() {
    let guest = guest(&[], &[], true, false);

    let missing = ["com.apple.siri.context.service"];
    let state = reconcile(&guest, &[], SimulatorProfilePhase::Boot, &missing).await;

    assert_eq!(state.condition, SimulatorProfileCondition::Stock);
    assert_eq!(state.missing_in_runtime, strings(&missing));
    assert!(guest.arguments().is_empty());
}

#[tokio::test]
async fn a_guest_that_cannot_be_read_is_ineffective() {
    let guest = guest(&[], &[], true, true);

    let state = reconcile(&guest, &["com.apple.apsd"], SimulatorProfilePhase::Boot, &[]).await;

    assert_eq!(state.condition, SimulatorProfileCondition::Ineffective);
    assert!(state.effective_disabled.is_empty());
}
