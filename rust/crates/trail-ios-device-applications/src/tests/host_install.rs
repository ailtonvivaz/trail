use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use futures_util::FutureExt;
use trail_base::{TrailError, TrailErrorCode};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceApplicationPolicy, IosDeviceFailureContainment, IosDeviceHostInstallError, IosDeviceHostInstallFailure,
    IosDeviceHostInstallInterruption, IosDeviceHostInstallResult, IosDeviceHostInstalling,
    IosDeviceInstalledArtifactBook, IosDeviceServiceFailure,
};
use trail_runtime::SessionComponentFailure;

use super::fake_services::{Call, FakeServices, Script};
use super::{device_id, reason};
use crate::host_install_failure_mapper::{FALLBACK_MESSAGE, MESSAGE_LIMIT};
use crate::{
    IosDeviceApplicationProvider, IosDeviceApplicationProviderOptions, IosDeviceArtifactInfo,
    IosDeviceHostInstallFailureMapper, ProvisioningArtifact,
};

const UDID: &str = "00008150-001A2B3C4D5E6F70";
const APP: &str = "/tmp/ExampleApp.app";
const IPA: &str = "/tmp/ExampleApp.ipa";

type Outcome = Result<IosDeviceHostInstallResult, IosDeviceHostInstallError>;

/// A host installer that answers what the test scripts and records what it was asked.
struct FakeHostInstaller {
    requests: Mutex<Vec<(PathBuf, String)>>,
    outcome: Outcome,
}

#[async_trait]
impl IosDeviceHostInstalling for FakeHostInstaller {
    async fn install(&self, artifact_url: &Path, device_udid: &str) -> Outcome {
        self.requests.lock().unwrap().push((artifact_url.to_path_buf(), device_udid.to_owned()));
        self.outcome.clone()
    }
}

struct Harness {
    fake: Arc<FakeServices>,
    host: Arc<FakeHostInstaller>,
    book: Arc<IosDeviceInstalledArtifactBook>,
    provider: IosDeviceApplicationProvider,
}

fn harness_with(outcome: Outcome, script: Script, with_host: bool, platform: &'static str) -> Harness {
    let fake = FakeServices::new(script);
    let host = Arc::new(FakeHostInstaller { requests: Mutex::default(), outcome });
    let book = Arc::new(IosDeviceInstalledArtifactBook::new());
    let host_installer: Arc<dyn IosDeviceHostInstalling> = host.clone();
    let options = IosDeviceApplicationProviderOptions {
        policy: IosDeviceApplicationPolicy {
            is_under_test: Arc::new(|_| async { true }.boxed()),
            confirm: Arc::new(|_| async { Ok(()) }.boxed()),
            will_terminate: Arc::new(|_| async {}.boxed()),
        },
        book: Arc::clone(&book),
        pause: Arc::new(|_| async {}.boxed()),
        read_artifact: Arc::new(move |_| {
            Ok(IosDeviceArtifactInfo {
                artifact: ProvisioningArtifact {
                    supported_platforms: vec![platform.to_owned()],
                    ..ProvisioningArtifact::default()
                },
                bundle_identifier: Some("com.example.app".into()),
                sha256: None,
            })
        }),
        host_installer: with_host.then_some(host_installer),
        ..IosDeviceApplicationProviderOptions::default()
    };
    let provider = IosDeviceApplicationProvider::new(fake.clone(), device_id(UDID), UDID, options);
    Harness { fake, host, book, provider }
}

fn harness(outcome: Outcome) -> Harness {
    harness_with(outcome, Script::default(), true, "iPhoneOS")
}

impl Harness {
    fn requests(&self) -> Vec<(PathBuf, String)> {
        self.host.requests.lock().unwrap().clone()
    }

    async fn install_error(&self) -> TrailError {
        self.provider.install_application(Path::new(APP)).await.unwrap_err()
    }
}

fn installed() -> Outcome {
    Ok(IosDeviceHostInstallResult::Installed)
}

fn raw_failure(json: Option<&str>, stderr: &str, termination: &str) -> IosDeviceHostInstallFailure {
    IosDeviceHostInstallFailure {
        termination: termination.into(),
        output_json: json.map(|json| json.as_bytes().to_vec()),
        standard_error: stderr.into(),
    }
}

fn failed(stderr: &str) -> Outcome {
    Ok(IosDeviceHostInstallResult::Failed(raw_failure(None, stderr, "exited(1)")))
}

fn interrupted(kind: IosDeviceHostInstallInterruption) -> Outcome {
    Err(IosDeviceHostInstallError::Interrupted(kind))
}

#[tokio::test]
async fn it_installs_a_folder_and_an_ipa_through_the_host_tool_and_not_through_the_services() {
    for url in [APP, IPA] {
        let harness = harness(installed());
        let id = harness.provider.install_application(Path::new(url)).await.unwrap();
        assert_eq!(id.as_deref(), Some("com.example.app"));
        assert_eq!(harness.requests(), [(PathBuf::from(url), UDID.to_owned())]);
        assert!(harness.fake.calls().is_empty());
    }
}

#[tokio::test]
async fn without_the_host_tool_it_installs_through_the_device_services() {
    let harness = harness(Ok(IosDeviceHostInstallResult::Unavailable));
    harness.provider.install_application(Path::new(APP)).await.unwrap();
    assert_eq!(harness.requests().len(), 1);
    assert_eq!(harness.fake.calls(), [Call::Install(APP.into())]);

    let bare = harness_with(installed(), Script::default(), false, "iPhoneOS");
    bare.provider.install_application(Path::new(APP)).await.unwrap();
    assert!(bare.requests().is_empty());
    assert_eq!(bare.fake.calls(), [Call::Install(APP.into())]);
}

#[tokio::test]
async fn a_host_tool_failure_ends_the_install() {
    let harness = harness(failed("something went wrong"));
    assert_eq!(harness.install_error().await.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(harness.requests().len(), 1);
    assert!(harness.fake.calls().is_empty());
}

#[tokio::test]
async fn a_precheck_refusal_runs_nothing() {
    let harness = harness_with(installed(), Script::default(), true, "iPhoneSimulator");
    let error = harness.install_error().await;
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::SimulatorBuild.as_str()));
    assert!(harness.requests().is_empty());
    assert!(harness.fake.calls().is_empty());
}

#[tokio::test]
async fn the_artifact_is_remembered_only_when_the_install_succeeded() {
    for outcome in [failed("no"), interrupted(IosDeviceHostInstallInterruption::TimedOut)] {
        let harness = harness(outcome);
        harness.install_error().await;
        assert_eq!(harness.book.entry("com.example.app"), None);
    }
    let harness = harness(installed());
    harness.provider.install_application(Path::new(IPA)).await.unwrap();
    assert_eq!(harness.book.entry("com.example.app").map(|entry| entry.url), Some(PathBuf::from(IPA)));
}

#[tokio::test]
async fn reset_installs_again_through_the_same_route() {
    let folder = tempfile::tempdir().unwrap();
    let url = folder.path().join("ExampleApp.app");
    std::fs::create_dir_all(&url).unwrap();
    let harness = harness(installed());
    harness.provider.install_application(&url).await.unwrap();
    harness.provider.reset_application("com.example.app").await.unwrap();
    let request = (url.clone(), UDID.to_owned());
    assert_eq!(harness.requests(), [request.clone(), request]);
    assert!(!harness.fake.calls().contains(&Call::Install(url)));
    assert!(harness.fake.calls().contains(&Call::Uninstall("com.example.app".into())));
}

#[tokio::test]
async fn a_timeout_or_cancellation_after_the_command_started_is_an_unknown_outcome() {
    for kind in [IosDeviceHostInstallInterruption::TimedOut, IosDeviceHostInstallInterruption::Cancelled] {
        let harness = harness(interrupted(kind));
        let error = harness.install_error().await;
        assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
        assert!(!error.retryable && error.is_generation_intact());
        assert!(harness.fake.calls().is_empty());
        assert_eq!(harness.requests().len(), 1);
    }
}

#[tokio::test]
async fn a_host_tool_that_could_not_run_is_an_error_of_the_call_with_no_second_attempt() {
    let unexpected = TrailError::new(TrailErrorCode::Internal, "The subprocess could not be executed.");
    let harness = harness(Err(IosDeviceHostInstallError::Unexpected(unexpected.clone())));
    assert_eq!(harness.install_error().await, unexpected);
    assert!(harness.fake.calls().is_empty());
}

#[tokio::test]
async fn a_lookup_of_the_host_tool_that_timed_out_fails_the_install_with_no_xcode_hint() {
    let timeout = TrailError::new(TrailErrorCode::Timeout, "No answer.").retryable(true);
    let harness = harness(Err(IosDeviceHostInstallError::Unexpected(timeout)));
    let error = harness.install_error().await;
    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.retryable && !error.message.contains("Xcode"));
    assert!(harness.fake.calls().is_empty());
}

#[tokio::test]
async fn the_device_services_path_says_that_xcode_makes_trail_install_through_core_device() {
    for failure in [
        IosDeviceServiceFailure::Unavailable("device socket io failed".into()),
        IosDeviceServiceFailure::Refused("no".into()),
    ] {
        let script = Script { failure: Some(failure), ..Script::default() };
        let harness = harness_with(Ok(IosDeviceHostInstallResult::Unavailable), script, true, "iPhoneOS");
        // Only a Mac has it.
        assert_eq!(harness.install_error().await.message.contains("Xcode"), cfg!(target_os = "macos"));
    }
}

#[tokio::test]
async fn a_signature_diagnostic_of_the_device_services_path_has_no_xcode_hint() {
    let failure = IosDeviceServiceFailure::Refused("ApplicationVerificationFailed: 0xe8008015".into());
    let script = Script { failure: Some(failure), ..Script::default() };
    let harness = harness_with(Ok(IosDeviceHostInstallResult::Unavailable), script, true, "iPhoneOS");
    let error = harness.install_error().await;
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::SignatureInvalidForUdid.as_str()));
    assert!(!error.message.contains("Xcode"));
}

fn map(json: Option<&str>, stderr: &str) -> TrailError {
    IosDeviceHostInstallFailureMapper::trail_error(&raw_failure(json, stderr, "exited(1)"), &device_id(UDID))
}

#[test]
fn a_signature_or_profile_refusal_becomes_the_signature_diagnostic() {
    let json = r#"{"info":{"outcome":"failed"},"error":{"code":3002,"userInfo":{"NSLocalizedDescription":{"string":"Failed to install the app: ApplicationVerificationFailed (0xe8008015)"}}}}"#;
    let error = map(Some(json), "");
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::SignatureInvalidForUdid.as_str()));
    assert!(error.is_generation_intact());
}

#[test]
fn an_expired_profile_is_told_as_expired() {
    let error = map(Some(r#"{"error":{"localizedDescription":"The provisioning profile has expired."}}"#), "");
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::ProfileExpired.as_str()));
}

#[test]
fn a_locked_device_asks_the_user_to_unlock_it_and_blocked_is_not_locked() {
    let error = map(Some(r#"{"error":{"localizedDescription":"The device is locked."}}"#), "");
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::RequiresUnlock.as_str()));
    assert!(error.message.contains("unlock"));

    let blocked = map(Some(r#"{"error":{"localizedDescription":"Access was blocked."}}"#), "");
    assert_eq!(reason(&blocked), Some(IosDeviceFailureContainment::DEVICE_REFUSED_REASON));
}

#[test]
fn text_that_only_mentions_locked_things_is_not_a_locked_device() {
    let keychain = map(Some(r#"{"error":{"localizedDescription":"The keychain is locked."}}"#), "");
    assert_eq!(reason(&keychain), Some(IosDeviceFailureContainment::DEVICE_REFUSED_REASON));
}

#[test]
fn a_tool_killed_by_a_signal_leaves_the_outcome_unknown() {
    let failure = raw_failure(None, "", "signaled(9)");
    let error = IosDeviceHostInstallFailureMapper::trail_error(&failure, &device_id(UDID));
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(!error.retryable);
}

#[test]
fn a_device_core_device_cannot_reach_is_told_as_unreachable_and_the_session_goes_on() {
    let error = map(Some(r#"{"error":{"localizedDescription":"The device is not connected."}}"#), "");
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::DeviceDisconnected.as_str()));
    assert!(error.is_generation_intact());
}

#[test]
fn an_unknown_failure_json_still_gives_the_general_error_with_the_tools_message() {
    let json = r#"{"something":{"else":["entirely"]},"error":{"weird":[{"deep":"Strange failure text"}]}}"#;
    let error = map(Some(json), "ERROR: the install did not complete\n");
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.message.contains("the install did not complete"));
    assert_eq!(reason(&error), Some(IosDeviceFailureContainment::DEVICE_REFUSED_REASON));
}

#[test]
fn no_json_broken_json_and_no_message_still_give_a_useful_error() {
    assert!(map(None, "Could not do it\n").message.contains("Could not do it"));
    assert!(map(Some("not json {"), "last line").message.contains("last line"));
    assert!(map(None, "").message.contains(FALLBACK_MESSAGE));
}

#[test]
fn the_message_for_the_person_is_bounded() {
    let json = format!(r#"{{"error":{{"NSLocalizedDescription":"{}"}}}}"#, "x".repeat(5_000));
    assert!(map(Some(&json), "").message.chars().count() < MESSAGE_LIMIT + 200);
}
