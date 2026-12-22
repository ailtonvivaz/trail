use std::sync::Arc;
use std::time::Duration;

use trail_ios_device_contracts::{IosDeviceForegroundProcess, IosDeviceInstalledApp, IosDeviceServiceFailure};
use trail_runtime::{ApplicationContextEvidence, ApplicationSurface};

use super::device_id;
use super::fake_services::{Call, FakeServices, Script};
use crate::{IosDeviceApplicationContextProvider, IosDeviceApplicationContextProviderOptions};

const UDID: &str = "00008140-001A2B3C4D5E801C";
const SAMPLE_PATH: &str = "/private/var/containers/Bundle/Application/AAAA/Sample.app";
const SETTINGS_PATH: &str = "/Applications/Preferences.app";
const KEYBOARD: &str = "/System/Library/PrivateFrameworks/InputUI.app/InputUI";
const SPRING_BOARD: &str = "/System/Library/CoreServices/SpringBoard.app/SpringBoard";

fn apps() -> Vec<IosDeviceInstalledApp> {
    let app = |id: &str, path: &str| IosDeviceInstalledApp::new(id, id, path);
    let mut spring_board = app("com.apple.springboard", "/System/Library/CoreServices/SpringBoard.app");
    spring_board.is_hidden = true;
    vec![app("com.example.sample", SAMPLE_PATH), app("com.apple.Preferences", SETTINGS_PATH), spring_board]
}

fn process(pid: u32, executable: &str, foreground: Option<bool>) -> IosDeviceForegroundProcess {
    let mut process = IosDeviceForegroundProcess::new(pid);
    process.name = format!("p{pid}");
    process.real_app_name = executable.to_owned();
    process.foreground_running = foreground;
    process
}

fn fake(processes: Vec<IosDeviceForegroundProcess>) -> Arc<FakeServices> {
    FakeServices::new(Script { apps: apps(), foreground_processes: processes, ..Script::default() })
}

fn provider(fake: &Arc<FakeServices>, poll_interval: Option<Duration>) -> Arc<IosDeviceApplicationContextProvider> {
    let mut options = IosDeviceApplicationContextProviderOptions::default();
    if let Some(poll_interval) = poll_interval {
        options.poll_interval = poll_interval;
    }
    Arc::new(IosDeviceApplicationContextProvider::new(fake.clone(), device_id(UDID), UDID, options))
}

fn sample(foreground: bool) -> IosDeviceForegroundProcess {
    process(2, &format!("{SAMPLE_PATH}/Sample"), Some(foreground))
}

fn settings() -> IosDeviceForegroundProcess {
    process(3, &format!("{SETTINGS_PATH}/Preferences"), Some(false))
}

#[tokio::test]
async fn the_users_app_wins_over_the_system_ui_services_that_also_report_foreground() {
    let fake = fake(vec![process(1, KEYBOARD, Some(true)), sample(true), settings()]);
    let observation = provider(&fake, None).reconcile().await.unwrap();
    assert_eq!(observation.surface, ApplicationSurface::Application("com.example.sample".into()));
    assert_eq!(observation.visible_application_ids, ["com.example.sample"]);
    assert_eq!(observation.home_application_id.as_deref(), Some("com.apple.springboard"));
}

#[tokio::test]
async fn nothing_foreground_that_is_a_home_screen_app_means_home() {
    let mut daemon = process(4, "/usr/libexec/daemon", Some(true));
    daemon.is_application = false;
    let fake = fake(vec![
        process(1, KEYBOARD, Some(true)),
        process(2, SPRING_BOARD, Some(true)),
        process(3, &format!("{SAMPLE_PATH}/Sample"), None),
        daemon,
    ]);
    let observation = provider(&fake, None).reconcile().await.unwrap();
    assert_eq!(observation.surface, ApplicationSurface::Home);
    assert!(observation.visible_application_ids.is_empty());
    assert_eq!(observation.evidence, ApplicationContextEvidence::Home);
}

#[tokio::test]
async fn every_app_with_a_live_process_runs_and_one_without_does_not() {
    let fake = fake(vec![process(2, SPRING_BOARD, Some(true)), settings()]);
    let observation = provider(&fake, None).reconcile().await.unwrap();
    let run_state = observation.run_state.unwrap();
    assert_eq!(run_state.is_running("com.apple.Preferences"), Some(true));
    assert_eq!(run_state.is_running("com.example.sample"), Some(false));
}

#[tokio::test]
async fn the_installed_list_is_read_once_for_a_known_app_and_not_again_for_a_system_service() {
    let fake = fake(vec![process(1, KEYBOARD, Some(true)), sample(true)]);
    let provider = provider(&fake, None);
    for _ in 0..3 {
        provider.reconcile().await.unwrap();
    }
    let reads = fake.calls().into_iter().filter(|call| *call == Call::InstalledApps(false)).count();
    assert_eq!(reads, 1);
}

#[tokio::test]
async fn a_device_read_failure_is_a_trail_error() {
    let fake = FakeServices::new(Script {
        failure: Some(IosDeviceServiceFailure::Unsupported("no ddi".into())),
        ..Script::default()
    });
    assert!(provider(&fake, None).reconcile().await.is_err());
}

#[tokio::test]
async fn the_stream_yields_the_first_reading_then_only_changes() {
    let fake = fake(vec![sample(true)]);
    let provider = provider(&fake, Some(Duration::from_millis(5)));
    let mut stream = provider.observe();
    let first = stream.next().await.unwrap().unwrap();
    assert_eq!(first.surface, ApplicationSurface::Application("com.example.sample".into()));
    fake.update(|script| script.foreground_processes = vec![sample(false)]);
    let second = stream.next().await.unwrap().unwrap();
    assert_eq!(second.surface, ApplicationSurface::Home);
    assert!(second.sequence > first.sequence);
}
