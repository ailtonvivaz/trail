use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use futures_util::FutureExt;
use trail_application::{
    ApplicationBuildType, ApplicationDataAccess, ApplicationDistribution, ApplicationLaunchOptions,
};
use trail_base::{TrailError, TrailErrorCode};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceAppDetails, IosDeviceAppIcon, IosDeviceApplicationPolicy, IosDeviceCallKind, IosDeviceFailureContainment,
    IosDeviceFailureContext, IosDeviceInstalledApp, IosDeviceProcess, IosDeviceServiceFailure, IosDeviceSignal,
    IosDeviceSlowLinkTracker,
};
use trail_runtime::{ConfirmableEffect, SessionComponentFailure};

use super::fake_services::{Call, FakeServices, Script};
use super::{device_id, reason};
use crate::{
    IosDeviceApplicationMapper, IosDeviceApplicationProvider, IosDeviceApplicationProviderOptions,
    IosDeviceArtifactInfo, ProvisioningArtifact,
};

const UDID: &str = "00008140-001A2B3C4D5E801C";
const BUNDLE_PATH: &str = "/private/var/containers/Bundle/Application/AAAA/ExampleApp.app";

#[derive(Default)]
struct Notes {
    terminated: Mutex<Vec<String>>,
    confirmed: Mutex<Vec<ConfirmableEffect>>,
}

pub(super) struct Harness {
    pub(super) fake: Arc<FakeServices>,
    pub(super) provider: IosDeviceApplicationProvider,
    notes: Arc<Notes>,
}

pub(super) struct Setup {
    script: Script,
    under_test: Vec<&'static str>,
    confirms: bool,
    platforms: &'static str,
    slow_link: Option<Arc<IosDeviceSlowLinkTracker>>,
}

impl Default for Setup {
    fn default() -> Self {
        Self {
            script: script(&["com.example.app"], Vec::new()),
            under_test: vec!["com.example.app"],
            confirms: true,
            platforms: "iPhoneOS",
            slow_link: None,
        }
    }
}

pub(super) fn script(apps: &[&str], processes: Vec<IosDeviceProcess>) -> Script {
    Script {
        apps: apps.iter().map(|id| IosDeviceInstalledApp::new(*id, *id, BUNDLE_PATH)).collect(),
        processes,
        ..Script::default()
    }
}

impl Setup {
    pub(super) fn harness(self) -> Harness {
        let fake = FakeServices::new(self.script);
        let notes = Arc::new(Notes::default());
        let (under_test, confirms, platforms) = (self.under_test, self.confirms, self.platforms);
        let confirmed = Arc::clone(&notes);
        let terminated = Arc::clone(&notes);
        let policy = IosDeviceApplicationPolicy {
            is_under_test: Arc::new(move |id| {
                let found = under_test.contains(&id.as_str());
                async move { found }.boxed()
            }),
            confirm: Arc::new(move |request| {
                let result = if confirms {
                    confirmed.confirmed.lock().unwrap().push(request.effect);
                    Ok(())
                } else {
                    Err(request.required_error())
                };
                async move { result }.boxed()
            }),
            will_terminate: Arc::new(move |id| {
                terminated.terminated.lock().unwrap().push(id);
                async {}.boxed()
            }),
        };
        let options = IosDeviceApplicationProviderOptions {
            policy,
            pause: Arc::new(|_| async {}.boxed()),
            read_artifact: Arc::new(move |_| {
                Ok(IosDeviceArtifactInfo {
                    artifact: ProvisioningArtifact {
                        supported_platforms: vec![platforms.to_owned()],
                        ..ProvisioningArtifact::default()
                    },
                    bundle_identifier: Some("com.example.app".into()),
                    sha256: None,
                })
            }),
            slow_link: self.slow_link,
            ..IosDeviceApplicationProviderOptions::default()
        };
        let provider = IosDeviceApplicationProvider::new(fake.clone(), device_id(UDID), UDID, options);
        Harness { fake, provider, notes }
    }
}

pub(super) fn harness(script: Script) -> Harness {
    Setup { script, ..Setup::default() }.harness()
}

fn failing(failure: IosDeviceServiceFailure) -> Script {
    Script { failure: Some(failure), ..script(&["com.example.app"], Vec::new()) }
}

fn contain(
    failure: IosDeviceServiceFailure,
    kind: IosDeviceCallKind,
    generation_alive: bool,
    slow_link: Option<&IosDeviceSlowLinkTracker>,
) -> TrailError {
    IosDeviceFailureContainment::trail_error(
        &failure,
        kind,
        &device_id(UDID),
        generation_alive,
        IosDeviceFailureContext::Other,
        PhysicalDeviceDiagnostic::OsVersionUnsupported,
        &[],
        slow_link,
    )
}

#[tokio::test]
async fn it_lists_the_devices_apps_with_their_system_flag_path_and_versions() {
    let mut example = IosDeviceInstalledApp::new("com.example.app", "Example App", BUNDLE_PATH);
    example.version = Some("9.1".into());
    example.bundle_version = Some("42".into());
    let mut safari = IosDeviceInstalledApp::new("com.apple.mobilesafari", "Safari", "/Applications/MobileSafari.app");
    safari.is_first_party = true;
    let harness = harness(Script { apps: vec![example, safari], ..Script::default() });
    let apps = harness.provider.list_installed_applications().await.unwrap();
    let ids: Vec<&str> = apps.iter().map(|app| app.application_id.as_str()).collect();
    assert_eq!(ids, ["com.example.app", "com.apple.mobilesafari"]);
    assert_eq!(
        (apps[0].version.as_deref(), apps[0].build.as_deref(), apps[0].is_system),
        (Some("9.1"), Some("42"), false)
    );
    assert!(apps[1].is_system);
    assert_eq!(harness.fake.calls(), [Call::InstalledApps(false)]);
}

#[tokio::test]
async fn only_a_lost_tunnel_is_told_as_not_ready_every_other_failure_is_contained() {
    let gone = harness(failing(IosDeviceServiceFailure::TunnelLost("gone".into())));
    let error = gone.provider.list_installed_applications().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(!error.is_generation_intact());

    let link = harness(failing(IosDeviceServiceFailure::Unavailable("link".into())));
    let error = link.provider.list_installed_applications().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(reason(&error), Some("service_link_lost"));
    assert!(error.is_generation_intact() && error.retryable);

    let slow = harness(failing(IosDeviceServiceFailure::Timeout("slow".into())));
    let error = slow.provider.activate_application("com.example.app").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(error.is_generation_intact() && !error.retryable);
    let error = slow.provider.list_installed_applications().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.is_generation_intact() && error.retryable);
}

#[test]
fn a_backoff_fail_fast_is_retryable_keeps_the_session_and_feeds_no_slow_link() {
    let tracker = IosDeviceSlowLinkTracker::new(1, Arc::new(|| {}));
    for kind in [IosDeviceCallKind::Read, IosDeviceCallKind::Change] {
        let failure = IosDeviceServiceFailure::BackingOff("waits 15s".into());
        let error = contain(failure, kind, true, Some(&tracker));
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert!(error.retryable && error.is_generation_intact());
        assert_eq!(error.message, "waits 15s");
        assert_eq!(reason(&error), Some(IosDeviceFailureContainment::SERVICE_BACKOFF_REASON));
    }
    assert!(!tracker.is_slow());
}

#[test]
fn a_generation_known_dead_wins_over_a_contained_failure() {
    let error = contain(IosDeviceServiceFailure::Timeout("slow".into()), IosDeviceCallKind::Read, false, None);
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(!error.is_generation_intact());
}

#[tokio::test]
async fn timeouts_in_a_row_with_the_tunnel_alive_flip_slow_link_and_an_answer_clears_it() {
    let flips = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&flips);
    let tracker = Arc::new(IosDeviceSlowLinkTracker::new(
        3,
        Arc::new(move || {
            counted.fetch_add(1, Ordering::SeqCst);
        }),
    ));
    let timeout = || IosDeviceServiceFailure::Timeout("s".into());
    for _ in 0..2 {
        contain(timeout(), IosDeviceCallKind::Read, true, Some(&tracker));
    }
    assert!(!tracker.is_slow());
    contain(timeout(), IosDeviceCallKind::Read, true, Some(&tracker));
    assert!(tracker.is_slow());
    assert_eq!(flips.load(Ordering::SeqCst), 1);
    // A lost tunnel is not a slow link.
    let other = IosDeviceSlowLinkTracker::new(1, Arc::new(|| {}));
    contain(IosDeviceServiceFailure::TunnelLost("x".into()), IosDeviceCallKind::Read, true, Some(&other));
    assert!(!other.is_slow());
    tracker.record_success();
    assert!(!tracker.is_slow());
    assert_eq!(flips.load(Ordering::SeqCst), 2);

    // Through the provider: failures count, a success resets.
    let harness = Setup {
        script: failing(IosDeviceServiceFailure::Timeout("slow".into())),
        slow_link: Some(Arc::clone(&tracker)),
        ..Setup::default()
    }
    .harness();
    for _ in 0..3 {
        assert!(harness.provider.list_installed_applications().await.is_err());
    }
    assert!(tracker.is_slow());
    harness.fake.update(|script| script.failure = None);
    harness.provider.list_installed_applications().await.unwrap();
    assert!(!tracker.is_slow());
}

#[test]
fn the_devices_own_refusal_keeps_its_diagnostic_and_is_marked_contained() {
    let failure = IosDeviceServiceFailure::Refused("ApplicationVerificationFailed".into());
    let error = contain(failure, IosDeviceCallKind::Install, true, None);
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert!(error.is_generation_intact());
    assert_eq!(reason(&error), Some("signature_invalid_for_udid"));
}

#[tokio::test]
async fn launch_relaunches_by_ending_the_running_app_first_and_activate_never_does() {
    let harness = harness(script(&["com.example.app"], Vec::new()));
    let options = ApplicationLaunchOptions { relaunch: true, arguments: vec!["-x".into()] };
    harness.provider.launch_application("com.example.app", &options).await.unwrap();
    harness.provider.activate_application("com.example.app").await.unwrap();
    let launch = |arguments: &[&str], terminate_existing| Call::Launch {
        bundle_identifier: "com.example.app".into(),
        arguments: arguments.iter().map(|a| (*a).to_owned()).collect(),
        environment: 0,
        terminate_existing,
    };
    assert_eq!(harness.fake.calls(), [launch(&["-x"], true), launch(&[], false)]);
    assert_eq!(*harness.notes.terminated.lock().unwrap(), ["com.example.app"]);
}

#[tokio::test]
async fn a_launch_the_device_refuses_stays_a_refusal_when_the_app_list_cannot_explain_it() {
    let harness =
        harness(Script { failure: Some(IosDeviceServiceFailure::Refused("no such app".into())), ..Script::default() });
    let error = harness.provider.activate_application("x.y").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(reason(&error), Some("device_refused"));
}

#[tokio::test]
async fn terminate_signals_only_the_apps_own_process_sigterm_then_sigkill_when_it_stays() {
    let running = IosDeviceProcess { pid: 321, executable: Some(format!("file://{BUNDLE_PATH}/ExampleApp")) };
    let other = IosDeviceProcess { pid: 9, executable: Some("/usr/libexec/other".into()) };
    let harness = harness(script(&["com.example.app"], vec![running, other]));
    // The scripted process list is static, so the process survives SIGTERM and the provider escalates.
    harness.provider.terminate_application("com.example.app").await.unwrap();
    let signals: Vec<IosDeviceSignal> = harness
        .fake
        .calls()
        .into_iter()
        .filter_map(|call| match call {
            Call::Signal(321, signal) => Some(signal),
            _ => None,
        })
        .collect();
    assert_eq!(signals, [IosDeviceSignal::Terminate, IosDeviceSignal::Kill]);
    assert!(!harness.fake.calls().contains(&Call::Signal(9, IosDeviceSignal::Terminate)));
    assert_eq!(*harness.notes.terminated.lock().unwrap(), ["com.example.app"]);
}

#[tokio::test]
async fn terminate_refuses_an_app_not_under_test_and_an_app_not_running_is_already_done() {
    let harness = harness(script(&["com.example.app", "com.other"], Vec::new()));
    let error = harness.provider.terminate_application("com.other").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Forbidden);
    assert_eq!(reason(&error), Some("outside_app_under_test"));
    harness.provider.terminate_application("com.example.app").await.unwrap();
    assert!(!harness.fake.calls().iter().any(|call| matches!(call, Call::Signal(..))));
}

#[tokio::test]
async fn uninstall_needs_the_app_under_test_and_a_confirmation_and_confirms_by_listing() {
    let kept = harness(Script { keeps_uninstalled: true, ..script(&["com.example.app"], Vec::new()) });
    let error = kept.provider.uninstall_application("com.example.app").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(*kept.notes.confirmed.lock().unwrap(), [ConfirmableEffect::APPLICATION_UNINSTALL]);

    let removed = harness(script(&["com.example.app"], Vec::new()));
    removed.provider.uninstall_application("com.example.app").await.unwrap();

    let uninstall = Call::Uninstall("com.example.app".into());
    let outside = Setup { under_test: Vec::new(), ..Setup::default() }.harness();
    let error = outside.provider.uninstall_application("com.example.app").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::Forbidden);
    assert!(!outside.fake.calls().contains(&uninstall));

    let unconfirmed = Setup { confirms: false, ..Setup::default() }.harness();
    let error = unconfirmed.provider.uninstall_application("com.example.app").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert!(!unconfirmed.fake.calls().contains(&uninstall));
}

#[tokio::test]
async fn uninstalling_an_app_that_is_not_there_says_so_before_asking_the_person() {
    let absent = harness(script(&["com.other"], Vec::new()));
    let error = absent.provider.uninstall_application("com.example.app").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotInstalled);
    assert!(absent.notes.confirmed.lock().unwrap().is_empty());
    assert!(!absent.fake.calls().contains(&Call::Uninstall("com.example.app".into())));
}

#[tokio::test]
async fn install_runs_the_precheck_first_and_a_simulator_build_never_reaches_the_device() {
    let url = Path::new("/tmp/ExampleApp.ipa");
    let simulator = Setup { platforms: "iPhoneSimulator", ..Setup::default() }.harness();
    let error = simulator.provider.install_application(url).await.unwrap_err();
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::SimulatorBuild.as_str()));
    assert!(simulator.fake.calls().is_empty());

    let good = Setup::default().harness();
    let installed = good.provider.install_application(url).await.unwrap();
    assert_eq!(installed.as_deref(), Some("com.example.app"));
    assert_eq!(good.fake.calls(), [Call::Install(url.to_path_buf())]);
}

#[tokio::test]
async fn the_devices_install_refusal_is_told_as_a_signature_problem() {
    let harness =
        harness(failing(IosDeviceServiceFailure::Refused("ApplicationVerificationFailed: 0xe8008015".into())));
    let error = harness.provider.install_application(Path::new("/tmp/ExampleApp.ipa")).await.unwrap_err();
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::SignatureInvalidForUdid.as_str()));
}

#[tokio::test]
async fn reset_needs_the_artifact_trail_installed_then_uninstalls_and_installs_it_again() {
    let folder = tempfile::tempdir().unwrap();
    let url: PathBuf = folder.path().join("ExampleApp.app");
    std::fs::create_dir_all(&url).unwrap();
    let harness = harness(script(&[], Vec::new()));
    let error = harness.provider.reset_application("com.example.app").await.unwrap_err();
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::RequiresLocalArtifact.as_str()));
    assert!(harness.fake.calls().is_empty());

    harness.provider.install_application(&url).await.unwrap();
    harness.provider.reset_application("com.example.app").await.unwrap();
    assert_eq!(
        harness.fake.calls(),
        [
            Call::Install(url.clone()),
            Call::Uninstall("com.example.app".into()),
            Call::InstalledApps(true),
            Call::Install(url.clone()),
        ]
    );
    assert_eq!(*harness.notes.confirmed.lock().unwrap(), [ConfirmableEffect::APPLICATION_RESET]);
}

#[tokio::test]
async fn clear_data_and_export_are_physical_unsupported() {
    let harness = Setup::default().harness();
    let unsupported = Some(PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str());
    let error = harness.provider.clear_application_data("com.example.app").await.unwrap_err();
    assert_eq!(reason(&error), unsupported);
    let error = harness.provider.export_application("com.example.app", Path::new("/tmp")).await.unwrap_err();
    assert_eq!(reason(&error), unsupported);
    assert!(harness.fake.calls().is_empty());
}

#[tokio::test]
async fn details_map_the_entitlements_to_build_type_data_access_and_distribution() {
    let details = IosDeviceAppDetails {
        bundle_identifier: "com.example.app".into(),
        minimum_os_version: Some("16.0".into()),
        platform_version: Some("26.2".into()),
        xcode_version: Some("2620".into()),
        get_task_allow: Some(true),
        url_schemes: vec!["exampleapp".into()],
        link_domains: vec!["www.app.example.com".into()],
        static_disk_usage: Some(1000),
        dynamic_disk_usage: Some(50),
        ..IosDeviceAppDetails::default()
    };
    let harness = harness(Script { details: Some(details), ..script(&["com.example.app"], Vec::new()) });
    let with_size = harness.provider.application_details("com.example.app", true).await.unwrap();
    assert_eq!(with_size.push_unavailable_reason.as_deref(), Some("push_requires_simulator"));
    assert_eq!(with_size.build_type, Some(ApplicationBuildType::Debug));
    assert_eq!(with_size.data_access, Some(ApplicationDataAccess::Full));
    assert_eq!(with_size.distribution, Some(ApplicationDistribution::Development));
    assert_eq!(with_size.url_schemes, ["exampleapp"]);
    assert_eq!(with_size.link_domains, ["www.app.example.com"]);
    assert_eq!((with_size.bundle_size_bytes, with_size.data_size_bytes), (Some(1000), Some(50)));
    assert_eq!(with_size.application.application_id, "com.example.app");
    let without = harness.provider.application_details("com.example.app", false).await.unwrap();
    assert_eq!(without.data_size_bytes, None);

    let store = IosDeviceAppDetails {
        bundle_identifier: "x".into(),
        signer_identity: Some("Apple iPhone OS Application Signing".into()),
        file_sharing_enabled: Some(true),
        ..IosDeviceAppDetails::default()
    };
    assert_eq!(IosDeviceApplicationMapper::distribution(&store), ApplicationDistribution::Store);
    assert_eq!(IosDeviceApplicationMapper::data_access(&store), ApplicationDataAccess::Documents);
    assert_eq!(IosDeviceApplicationMapper::data_access(&IosDeviceAppDetails::default()), ApplicationDataAccess::None);
}

#[tokio::test]
async fn an_app_that_is_not_installed_is_application_not_installed_on_details() {
    let harness = harness(script(&[], Vec::new()));
    let error = harness.provider.application_details("nope", false).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotInstalled);
}

#[tokio::test]
async fn the_icon_is_the_devices_png_and_a_placeholder_is_not_the_apps_art() {
    let png = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00];
    let icon =
        |is_placeholder| IosDeviceAppIcon { png: png.clone(), pixel_width: 180.0, pixel_height: 180.0, is_placeholder };
    let real = harness(Script { icon: icon(false), ..Script::default() });
    let answered = real.provider.application_icon("com.example.app").await.unwrap();
    assert_eq!(answered.data.as_ref(), Some(&png));
    assert_eq!(real.fake.calls(), [Call::Icon("com.example.app".into(), IosDeviceApplicationProvider::ICON_SIDE)]);

    let placeholder = harness(Script { icon: icon(true), ..Script::default() });
    assert_eq!(placeholder.provider.application_icon("com.example.app").await.unwrap().data, None);
}

#[test]
fn process_paths_match_the_app_bundle_across_private_and_file_spellings() {
    let matches = |executable| IosDeviceApplicationMapper::is_process(executable, BUNDLE_PATH);
    assert!(matches(Some("file:///var/containers/Bundle/Application/AAAA/ExampleApp.app/ExampleApp")));
    assert!(matches(Some("/private/var/containers/Bundle/Application/AAAA/ExampleApp.app/ExampleApp")));
    assert!(!matches(Some("/private/var/containers/Bundle/Application/AAAA/ExampleApp.app.old/ExampleApp")));
    assert!(!matches(None));
}
