//! Inventory, icons, install, lifecycle and deep links of one device's applications, over `adb`.

use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandRunner, CommandTermination,
};
use trail_android::{
    AndroidApplicationProvider, AndroidScreenshotCommand, AndroidScreenshotCommandExecuting,
    AndroidScreenshotCommandExecutionError, AndroidScreenshotCommandResult, AndroidScreenshotCommandTermination,
    AndroidShell,
};
use trail_application::{
    ApplicationIconAvailability, ApplicationIconLimits, ApplicationIconUnavailableReason, ApplicationLaunchOptions,
};
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};

const ADB_PATH: &str = "/sdk/platform-tools/adb";
const SERIAL: &str = "emulator-5554";
const RUNNER_APPLICATION_ID: &str = "app.vivaz.trail.runner";
const SAMPLE: &str = "com.example.Sample";
const COMPONENT: &str = "com.example.Sample/.MainActivity";
const COMMAND_TIMEOUT: Duration = Duration::from_secs(30);
const INSTALL_TIMEOUT: Duration = Duration::from_secs(180);
const COMMAND_OUTPUT_LIMIT: usize = 1024 * 1024;
const INVENTORY_OUTPUT_LIMIT: usize = 16 * 1024 * 1024;
const INSTALLED_PACKAGE_PATH: &str = "package:/data/app/~~HASH/base.apk\n";

fn adb(arguments: &[&str]) -> Vec<String> {
    ["-s", SERIAL].iter().chain(arguments).map(|word| (*word).to_owned()).collect()
}

fn package_path(id: &str) -> Vec<String> {
    adb(&["shell", "pm", "path", "--user", "0", id])
}

fn resolve(id: &str) -> Vec<String> {
    adb(&[
        "shell",
        "cmd",
        "package",
        "resolve-activity",
        "--user",
        "0",
        "--components",
        "-a",
        "android.intent.action.MAIN",
        "-c",
        "android.intent.category.LAUNCHER",
        id,
    ])
}

fn start(component: &str) -> Vec<String> {
    adb(&[
        "shell",
        "am",
        "start",
        "--user",
        "0",
        "-W",
        "-a",
        "android.intent.action.MAIN",
        "-c",
        "android.intent.category.LAUNCHER",
        "-n",
        component,
    ])
}

fn force_stop(id: &str) -> Vec<String> {
    adb(&["shell", "am", "force-stop", "--user", "0", id])
}

fn pidof(id: &str) -> Vec<String> {
    adb(&["shell", "pidof", id])
}

fn dumpsys(id: &str) -> Vec<String> {
    adb(&["shell", "dumpsys", "activity", "activities", id])
}

fn clear(id: &str) -> Vec<String> {
    adb(&["shell", "pm", "clear", "--user", "0", id])
}

fn open_url_arguments(url: &str) -> Vec<String> {
    let word = AndroidShell::quote_unless_plain(url);
    adb(&["shell", "am", "start", "--user", "0", "-W", "-a", "android.intent.action.VIEW", "-d", &word])
}

fn install(user: &str, path: &Path) -> Vec<String> {
    adb(&["install", "--user", user, "-r", path.to_str().unwrap()])
}

fn icon_uri(id: &str) -> String {
    format!("content://app.vivaz.trail.runner.metadata/application-icons/{id}")
}

fn icon_metadata_arguments(id: &str) -> Vec<String> {
    adb(&["shell", "content", "query", "--user", "0", "--uri", &icon_uri(id)])
}

fn icon_binary_arguments(id: &str) -> Vec<String> {
    adb(&["exec-out", "content", "read", "--user", "0", "--uri", &icon_uri(id)])
}

fn labels_arguments() -> Vec<String> {
    adb(&[
        "exec-out",
        "content",
        "read",
        "--user",
        "0",
        "--uri",
        "content://app.vivaz.trail.runner.metadata/application-labels",
    ])
}

fn query_activities() -> Vec<String> {
    adb(&[
        "shell",
        "cmd",
        "package",
        "query-activities",
        "--user",
        "0",
        "--components",
        "-a",
        "android.intent.action.MAIN",
        "-c",
        "android.intent.category.LAUNCHER",
    ])
}

fn third_party() -> Vec<String> {
    adb(&["shell", "pm", "list", "packages", "--user", "0", "-3"])
}

fn versions(ids: &[&str]) -> Vec<String> {
    let script = format!(
        "for p in {}; do echo \"PKG $p\"; dumpsys package $p 2>/dev/null | grep -E -m2 \"versionCode=|versionName=\"; done",
        ids.join(" ")
    );
    adb(&["shell", &script])
}

fn icon_metadata(version_code: u64, last_update_time: u64) -> String {
    format!("Row: 0 versionCode={version_code}, lastUpdateTime={last_update_time}, iconResourceID=2130830001\n")
}

fn png(suffix: u8) -> Vec<u8> {
    vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, suffix]
}

enum Outcome {
    Result(CommandResult),
    Failure(CommandErrorKind),
}

struct Stub(Vec<String>, Outcome);

fn command_result(termination: CommandTermination, stdout: &str, stderr: &str) -> Outcome {
    Outcome::Result(CommandResult {
        termination,
        standard_output: stdout.to_owned(),
        standard_error: stderr.to_owned(),
    })
}

fn ok(arguments: Vec<String>, stdout: &str) -> Stub {
    Stub(arguments, command_result(CommandTermination::Exited(0), stdout, ""))
}

fn ok_with_stderr(arguments: Vec<String>, stdout: &str, stderr: &str) -> Stub {
    Stub(arguments, command_result(CommandTermination::Exited(0), stdout, stderr))
}

fn failed(arguments: Vec<String>, stdout: &str, stderr: &str) -> Stub {
    Stub(arguments, command_result(CommandTermination::Exited(1), stdout, stderr))
}

#[derive(Default)]
struct ExecutorState {
    stubs: HashMap<Vec<String>, VecDeque<Outcome>>,
    invocations: Vec<(AndroidCommand, Duration)>,
    user_queries: usize,
}

/// Answers each command from the stubs of its arguments, in order. `am get-current-user` is
/// answered apart and kept out of the invocations.
struct Executor {
    state: Mutex<ExecutorState>,
    current_user: &'static str,
}

impl Executor {
    fn new(stubs: impl IntoIterator<Item = Stub>) -> Arc<Self> {
        Self::with_user(stubs, "0\n")
    }

    fn with_user(stubs: impl IntoIterator<Item = Stub>, current_user: &'static str) -> Arc<Self> {
        let mut state = ExecutorState::default();
        for Stub(arguments, outcome) in stubs {
            state.stubs.entry(arguments).or_default().push_back(outcome);
        }
        Arc::new(Self { state: Mutex::new(state), current_user })
    }

    fn invocations(&self) -> Vec<(AndroidCommand, Duration)> {
        self.state.lock().unwrap().invocations.clone()
    }

    fn arguments(&self) -> Vec<Vec<String>> {
        self.invocations().into_iter().map(|(command, _)| command.arguments).collect()
    }
}

impl CommandRunner for Executor {
    async fn run(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        let mut state = self.state.lock().unwrap();
        if command.arguments.ends_with(&["am".to_owned(), "get-current-user".to_owned()]) {
            state.user_queries += 1;
            return Ok(CommandResult {
                termination: CommandTermination::Exited(0),
                standard_output: self.current_user.to_owned(),
                standard_error: String::new(),
            });
        }
        state.invocations.push((command.clone(), timeout));
        match state.stubs.get_mut(&command.arguments).and_then(VecDeque::pop_front) {
            Some(Outcome::Result(result)) => Ok(result),
            Some(Outcome::Failure(kind)) => Err(CommandError::new(kind, &command, None)),
            None => Err(CommandError::new(
                CommandErrorKind::SubprocessFailed,
                &command,
                Some(format!("unexpected command: {:?}", command.arguments)),
            )),
        }
    }
}

type IconOutcome = Result<AndroidScreenshotCommandResult, AndroidScreenshotCommandExecutionError>;

fn bytes(exit: i32, stdout: impl Into<Vec<u8>>, stderr: &str) -> IconOutcome {
    Ok(AndroidScreenshotCommandResult::new(
        AndroidScreenshotCommandTermination::Exited(exit),
        stdout,
        stderr.as_bytes().to_vec(),
    ))
}

#[derive(Default)]
struct IconExecutor {
    outcomes: Mutex<VecDeque<IconOutcome>>,
    invocations: Mutex<Vec<(AndroidScreenshotCommand, Duration)>>,
}

impl IconExecutor {
    fn new(outcomes: impl IntoIterator<Item = IconOutcome>) -> Arc<Self> {
        Arc::new(Self { outcomes: Mutex::new(outcomes.into_iter().collect()), invocations: Mutex::default() })
    }

    fn invocations(&self) -> Vec<(AndroidScreenshotCommand, Duration)> {
        self.invocations.lock().unwrap().clone()
    }
}

#[async_trait]
impl AndroidScreenshotCommandExecuting for IconExecutor {
    async fn run(&self, command: AndroidScreenshotCommand, timeout: Duration) -> IconOutcome {
        self.invocations.lock().unwrap().push((command, timeout));
        let outcome = self.outcomes.lock().unwrap().pop_front();
        outcome.unwrap_or(Err(AndroidScreenshotCommandExecutionError::SubprocessFailed))
    }
}

fn provider_with_icons(executor: &Arc<Executor>, icons: &Arc<IconExecutor>) -> AndroidApplicationProvider {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_6_Pro").unwrap();
    AndroidApplicationProvider::new(ADB_PATH, SERIAL, Some(device_id), executor.clone())
        .with_icon_command_executor(icons.clone())
}

fn provider(executor: &Arc<Executor>) -> AndroidApplicationProvider {
    provider_with_icons(executor, &IconExecutor::new([]))
}

fn failure<T: std::fmt::Debug>(result: TrailResult<T>) -> TrailError {
    result.expect_err("the Android Application operation should fail")
}

fn has_detail(error: &TrailError, key: &str, value: &str) -> bool {
    error.details.iter().any(|detail| detail.key == key && detail.value == value)
}

struct Artifact {
    _root: tempfile::TempDir,
    path: PathBuf,
}

fn artifact(extension: &str, directory: bool) -> Artifact {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join(format!("Sample.{extension}"));
    if directory {
        std::fs::create_dir(&path).unwrap();
    } else {
        std::fs::write(&path, b"fixture").unwrap();
    }
    Artifact { _root: root, path }
}

#[tokio::test]
async fn lists_launchable_applications_deduplicates_activities_and_classifies_user_packages() {
    let executor = Executor::new([
        ok(
            query_activities(),
            "com.example.Sample/.MainActivity\r\ncom.android.settings/.Settings\r\ncom.example.Sample/.DeepLinkActivity\r\napp.vivaz.trail.runner/.RunnerActivity\r\napp.vivaz.trail.runner.test/.TestActivity\r\n",
        ),
        ok(third_party(), "package:com.example.Sample\r\npackage:app.vivaz.trail.runner\r\n"),
        ok(
            versions(&[SAMPLE]),
            "PKG com.example.Sample\r\n    versionCode=41 minSdk=24 targetSdk=36\r\n    versionName=2.3 beta\r\n",
        ),
    ]);
    let labels = IconExecutor::new([bytes(
        0,
        br#"{"applications":[{"applicationID":"com.example.Sample","label":" Sample, Inc.\n"},{"applicationID":"com.android.settings","label":"Settings"},{"applicationID":"com.example.Blank","label":"  "}]}"#
            .to_vec(),
        "",
    )]);

    let applications = provider_with_icons(&executor, &labels).list_installed_applications().await.unwrap();

    let ids: Vec<&str> = applications.iter().map(|app| app.application_id.as_str()).collect();
    assert_eq!(ids, ["com.android.settings", SAMPLE]);
    let system = &applications[0];
    let user = &applications[1];
    assert_eq!(user.name, "Sample, Inc.");
    assert_eq!(system.name, "Settings");
    let label_commands: Vec<Vec<String>> =
        labels.invocations().into_iter().map(|(command, _)| command.arguments).collect();
    assert_eq!(label_commands, [labels_arguments()]);
    assert!(!user.is_system);
    assert_eq!(user.bundle_path, None);
    assert_eq!(user.version.as_deref(), Some("2.3 beta"));
    assert_eq!(user.build.as_deref(), Some("41"));
    assert!(system.is_system);
    assert!(applications.iter().all(|app| !app.application_id.starts_with(RUNNER_APPLICATION_ID)));

    assert_eq!(executor.arguments(), [query_activities(), third_party(), versions(&[SAMPLE])]);
    for (command, timeout) in executor.invocations() {
        assert_eq!(command.executable, Path::new(ADB_PATH));
        assert_eq!(timeout, COMMAND_TIMEOUT);
        assert_eq!(command.output_limit_bytes, INVENTORY_OUTPUT_LIMIT);
    }
}

#[tokio::test]
async fn without_the_runners_labels_applications_keep_their_package_name() {
    for outcome in [bytes(1, Vec::new(), "Error while accessing provider"), bytes(0, b"not json".to_vec(), "")] {
        let executor = Executor::new([
            ok(query_activities(), "com.example.Sample/.MainActivity\r\n"),
            ok(third_party(), "package:com.example.Sample\r\n"),
        ]);

        let applications =
            provider_with_icons(&executor, &IconExecutor::new([outcome])).list_installed_applications().await.unwrap();

        let names: Vec<&str> = applications.iter().map(|app| app.name.as_str()).collect();
        assert_eq!(names, [SAMPLE]);
    }
}

#[tokio::test]
async fn malformed_launchable_and_classification_inventories_fail_closed() {
    let launchables =
        Executor::new([ok(query_activities(), "not-a-component\n"), ok(third_party(), "package:com.example.Sample\n")]);
    let error = failure(provider(&launchables).list_installed_applications().await);
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);

    let classification = Executor::new([
        ok(query_activities(), "com.example.Sample/.MainActivity\n"),
        ok(third_party(), "com.example.Sample\n"),
    ]);
    let error = failure(provider(&classification).list_installed_applications().await);
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
}

#[tokio::test]
async fn the_explicit_no_activities_response_produces_an_empty_launchable_inventory() {
    let executor = Executor::new([
        ok(query_activities(), "No activities found\r\n"),
        ok(third_party(), "package:com.example.Headless\r\n"),
    ]);

    let applications = provider(&executor).list_installed_applications().await.unwrap();

    assert!(applications.is_empty());
}

#[tokio::test]
async fn a_failed_inventory_probe_does_not_return_a_partial_application_list() {
    let executor = Executor::new([
        ok(query_activities(), "com.example.Sample/.MainActivity\n"),
        failed(third_party(), "", "error: device offline"),
    ]);

    let error = failure(provider(&executor).list_installed_applications().await);

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
    assert!(has_detail(&error, "operation", "list"));
}

#[tokio::test]
async fn installs_a_regular_local_apk_with_replace_semantics_and_the_longer_deadline() {
    let apk = artifact("apk", false);
    let arguments = install("0", &apk.path);
    let sync = adb(&["shell", "sync"]);
    let executor =
        Executor::new([ok(arguments.clone(), "Performing Streamed Install\nSuccess\n"), ok(sync.clone(), "")]);

    provider(&executor).install_application(&apk.path).await.unwrap();

    assert_eq!(executor.arguments(), [arguments.clone(), sync]);
    let (command, timeout) = executor.invocations().remove(0);
    assert_eq!(command.executable, Path::new(ADB_PATH));
    assert_eq!(command.arguments, arguments);
    assert_eq!(command.output_limit_bytes, COMMAND_OUTPUT_LIMIT);
    assert_eq!(timeout, INSTALL_TIMEOUT);
}

#[tokio::test]
async fn an_emulator_sync_failure_preserves_the_install_receipt_without_retrying() {
    let directory = tempfile::tempdir().unwrap();
    let apk = write_apk(directory.path(), "com.example.app", true);
    let arguments = install("0", &apk);
    let sync = adb(&["shell", "sync"]);
    let executor = Executor::new([ok(arguments.clone(), "Success\n"), failed(sync.clone(), "", "device offline")]);

    let package = provider(&executor).install_application(&apk).await.unwrap();

    assert_eq!(package.as_deref(), Some("com.example.app"));
    assert_eq!(executor.arguments(), [arguments, sync]);
    assert!(executor.invocations()[1].1 < COMMAND_TIMEOUT);
}

#[tokio::test]
async fn a_physical_install_leaves_writeback_to_android() {
    let apk = artifact("apk", false);
    let arguments = install("0", &apk.path);
    let executor = Executor::new([ok(arguments.clone(), "Success\n")]);
    let device_id = DeviceId::new(DeviceNamespace::AndroidDevice, "TESTSERIAL01").unwrap();
    let phone = AndroidApplicationProvider::new(ADB_PATH, SERIAL, Some(device_id), executor.clone());

    phone.install_application(&apk.path).await.unwrap();

    assert_eq!(executor.arguments(), [arguments]);
}

#[tokio::test]
async fn a_secondary_current_user_is_named_in_the_package_and_activity_commands_and_asked_once() {
    let apk = artifact("apk", false);
    let install_arguments = install("150", &apk.path);
    let executor = Executor::with_user(
        [
            ok(install_arguments.clone(), "Success\n"),
            ok(adb(&["shell", "sync"]), ""),
            ok(adb(&["shell", "am", "force-stop", "--user", "150", SAMPLE]), ""),
            ok(adb(&["shell", "pm", "path", "--user", "150", SAMPLE]), INSTALLED_PACKAGE_PATH),
        ],
        "150\n",
    );
    let provider = provider(&executor);

    provider.install_application(&apk.path).await.unwrap();
    provider.terminate_application(SAMPLE).await.unwrap();

    assert_eq!(executor.state.lock().unwrap().user_queries, 1);
    assert_eq!(executor.arguments().first(), Some(&install_arguments));
}

#[tokio::test]
async fn extracts_a_real_png_through_the_runner_metadata_provider_with_bounded_binary_output() {
    let executor = Executor::new([
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(icon_metadata_arguments(SAMPLE), &icon_metadata(42, 1_000)),
    ]);
    let icons = IconExecutor::new([bytes(0, png(1), "")]);

    let icon = provider_with_icons(&executor, &icons).application_icon(SAMPLE).await.unwrap();

    assert_eq!(icon.descriptor.availability, ApplicationIconAvailability::Available);
    assert_eq!(icon.descriptor.media_type.as_deref(), Some("image/png"));
    assert_eq!(Some(icon.descriptor.byte_count), icon.data.as_ref().map(Vec::len));
    assert_eq!(icon.descriptor.sha256, icon.descriptor.revision);
    let (command, timeout) = icons.invocations().remove(0);
    assert_eq!(command.arguments, icon_binary_arguments(SAMPLE));
    assert_eq!(command.standard_output_limit_bytes, ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES);
    assert_eq!(timeout, COMMAND_TIMEOUT);
}

fn icon_lookups(revisions: [(u64, u64); 2]) -> Arc<Executor> {
    Executor::new(revisions.into_iter().flat_map(|(version, updated)| {
        [
            ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
            ok(icon_metadata_arguments(SAMPLE), &icon_metadata(version, updated)),
        ]
    }))
}

#[tokio::test]
async fn a_matching_package_revision_reuses_the_session_scoped_icon_cache() {
    let executor = icon_lookups([(42, 1_000), (42, 1_000)]);
    let icons = IconExecutor::new([bytes(0, png(1), "")]);
    let provider = provider_with_icons(&executor, &icons);

    let first = provider.application_icon(SAMPLE).await.unwrap();
    let second = provider.application_icon(SAMPLE).await.unwrap();

    assert_eq!(first, second);
    assert_eq!(icons.invocations().len(), 1);
}

#[tokio::test]
async fn a_package_revision_change_invalidates_the_icon_cache() {
    let executor = icon_lookups([(42, 1_000), (43, 2_000)]);
    let icons = IconExecutor::new([bytes(0, png(1), ""), bytes(0, png(2), "")]);
    let provider = provider_with_icons(&executor, &icons);

    let first = provider.application_icon(SAMPLE).await.unwrap();
    let second = provider.application_icon(SAMPLE).await.unwrap();

    assert_ne!(first.descriptor.revision, second.descriptor.revision);
    assert_eq!(icons.invocations().len(), 2);
}

#[tokio::test]
async fn icon_payload_overflow_and_invalid_bytes_remain_typed_unavailability() {
    let executor = icon_lookups([(42, 1_000), (43, 2_000)]);
    let icons = IconExecutor::new([
        Err(AndroidScreenshotCommandExecutionError::OutputLimitExceeded),
        bytes(0, b"not an image".to_vec(), ""),
    ]);
    let provider = provider_with_icons(&executor, &icons);

    let oversized = provider.application_icon(SAMPLE).await.unwrap();
    let invalid = provider.application_icon(SAMPLE).await.unwrap();

    assert_eq!(
        oversized.descriptor.availability,
        ApplicationIconAvailability::Unavailable(ApplicationIconUnavailableReason::PayloadTooLarge)
    );
    assert_eq!(
        invalid.descriptor.availability,
        ApplicationIconAvailability::Unavailable(ApplicationIconUnavailableReason::InvalidImage)
    );
}

#[tokio::test]
async fn an_uninstalled_package_returns_typed_icon_unavailability() {
    let executor = Executor::new([failed(package_path(SAMPLE), "", "")]);

    let icon = provider(&executor).application_icon(SAMPLE).await.unwrap();

    assert_eq!(
        icon.descriptor.availability,
        ApplicationIconAvailability::Unavailable(ApplicationIconUnavailableReason::ApplicationNotInstalled)
    );
}

#[tokio::test]
async fn rejects_non_local_missing_non_apk_and_directory_install_artifacts_before_adb() {
    let wrong_extension = artifact("zip", false);
    let directory = artifact("apk", true);
    let missing = directory.path.with_file_name("missing.apk");
    let remote = PathBuf::from("https://example.invalid/Sample.apk");
    let executor = Executor::new([]);
    let provider = provider(&executor);

    for path in [&wrong_extension.path, &directory.path, &missing, &remote] {
        let error = failure(provider.install_application(path).await);
        assert_eq!(error.code, TrailErrorCode::InvalidArgument, "{}", path.display());
    }
    assert!(executor.invocations().is_empty());
}

#[tokio::test]
async fn uninstall_validates_installation_before_issuing_tokenized_adb_argv() {
    let uninstall = adb(&["uninstall", "--user", "0", SAMPLE]);
    let executor =
        Executor::new([ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH), ok(uninstall.clone(), "Success\n")]);

    provider(&executor).uninstall_application(SAMPLE).await.unwrap();

    assert_eq!(executor.arguments(), [package_path(SAMPLE), uninstall]);
}

#[tokio::test]
async fn uninstall_maps_an_absent_package_before_ambiguous_adb_failure_text() {
    let id = "com.example.Missing";
    let executor = Executor::new([ok(package_path(id), "")]);

    let error = failure(provider(&executor).uninstall_application(id).await);

    assert_eq!(error.code, TrailErrorCode::ApplicationNotInstalled);
    assert_eq!(executor.arguments(), [package_path(id)]);
}

#[tokio::test]
async fn an_ambiguous_uninstall_failure_remains_a_native_capability_failure() {
    let executor = Executor::new([
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(adb(&["uninstall", "--user", "0", SAMPLE]), "Failure [DELETE_FAILED_INTERNAL_ERROR]\n"),
    ]);

    let error = failure(provider(&executor).uninstall_application(SAMPLE).await);

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn launch_validates_installation_resolves_the_component_and_starts_it_explicitly() {
    let executor = Executor::new([
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(resolve(SAMPLE), "com.example.Sample/.MainActivity\r\n"),
        ok(start(COMPONENT), "Status: ok\n"),
    ]);

    provider(&executor).launch_application(SAMPLE, &ApplicationLaunchOptions::default()).await.unwrap();

    assert_eq!(executor.arguments(), [package_path(SAMPLE), resolve(SAMPLE), start(COMPONENT)]);
}

#[tokio::test]
async fn relaunch_performs_the_installation_fences_force_stop_resolve_and_start_in_order() {
    let executor = Executor::new([
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(force_stop(SAMPLE), ""),
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(resolve(SAMPLE), "com.example.Sample/.MainActivity\n"),
        ok(start(COMPONENT), "Status: ok\n"),
    ]);
    let options = ApplicationLaunchOptions { relaunch: true, arguments: Vec::new() };

    provider(&executor).launch_application(SAMPLE, &options).await.unwrap();

    assert_eq!(
        executor.arguments(),
        [package_path(SAMPLE), force_stop(SAMPLE), package_path(SAMPLE), resolve(SAMPLE), start(COMPONENT)]
    );
}

#[tokio::test]
async fn android_rejects_launch_arguments_without_running_any_native_command() {
    let executor = Executor::new([]);
    let options = ApplicationLaunchOptions { relaunch: false, arguments: vec!["--uitest".to_owned()] };

    let error = failure(provider(&executor).launch_application(SAMPLE, &options).await);

    assert_eq!(error.code, TrailErrorCode::InputUnsupported);
    assert!(has_detail(&error, "field", "arguments"));
    assert!(executor.invocations().is_empty());
}

#[tokio::test]
async fn activate_focuses_an_existing_task_from_package_affinity_and_intent_forms() {
    let id = "com.trail.sample.nativeandroid";
    let fixtures = [
        (
            "442",
            "* Task{111111 #441 type=standard A=10181:com.trail.sample.nativeandroid.beta U=0}\n* Task{9cb90f1 #442 type=standard A=10181:com.trail.sample.nativeandroid U=0}",
        ),
        ("57", "* Task{abcdef #57 type=standard I=com.trail.sample.nativeandroid/.MainActivity U=0}\n"),
    ];
    for (task, dump) in fixtures {
        let focus = adb(&["shell", "am", "task", "focus", task]);
        let executor = Executor::new([ok(pidof(id), "4548\n"), ok(dumpsys(id), dump), ok(focus.clone(), "")]);

        provider(&executor).activate_application(id).await.unwrap();

        assert_eq!(executor.arguments(), [pidof(id), dumpsys(id), focus]);
        let invocations = executor.invocations();
        let limits: Vec<usize> = invocations.iter().map(|(command, _)| command.output_limit_bytes).collect();
        assert_eq!(limits, [COMMAND_OUTPUT_LIMIT, INVENTORY_OUTPUT_LIMIT, COMMAND_OUTPUT_LIMIT]);
        assert!(invocations.iter().all(|(_, timeout)| *timeout == COMMAND_TIMEOUT));
    }
}

#[tokio::test]
async fn activate_distinguishes_an_installed_stopped_app_without_inspecting_recents() {
    let id = "com.example.Stopped";
    let executor = Executor::new([failed(pidof(id), "", ""), ok(package_path(id), INSTALLED_PACKAGE_PATH)]);

    let error = failure(provider(&executor).activate_application(id).await);

    assert_eq!(error.code, TrailErrorCode::ApplicationNotRunning);
    assert_eq!(executor.arguments(), [pidof(id), package_path(id)]);
}

#[tokio::test]
async fn activate_distinguishes_an_absent_package_after_the_stopped_process_fast_path() {
    let id = "com.example.Missing";
    let executor = Executor::new([failed(pidof(id), "", ""), failed(package_path(id), "", "")]);

    let error = failure(provider(&executor).activate_application(id).await);

    assert_eq!(error.code, TrailErrorCode::ApplicationNotInstalled);
    assert_eq!(executor.arguments(), [pidof(id), package_path(id)]);
}

/// A running app whose dump names no task of its own is brought forward by its launcher intent.
async fn activates_through_the_launcher(pid: &str, dump: &str) {
    let executor = Executor::new([
        ok(pidof(SAMPLE), pid),
        ok(dumpsys(SAMPLE), dump),
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(resolve(SAMPLE), "com.example.Sample/.MainActivity\n"),
        ok(start(COMPONENT), "Status: ok\n"),
    ]);

    provider(&executor).activate_application(SAMPLE).await.unwrap();

    assert_eq!(
        executor.arguments(),
        [pidof(SAMPLE), dumpsys(SAMPLE), package_path(SAMPLE), resolve(SAMPLE), start(COMPONENT)]
    );
}

#[tokio::test]
async fn activate_never_focuses_a_prefix_colliding_task_and_falls_back_to_the_launcher_intent() {
    activates_through_the_launcher("987\n", "* Task{aaaa #17 type=standard A=com.example.Sample.beta U=0}\n").await;
}

#[tokio::test]
async fn a_running_app_the_activity_dump_does_not_list_is_brought_forward_by_its_launcher_intent() {
    activates_through_the_launcher("4548\n", "ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)\n").await;
}

#[tokio::test]
async fn install_failures_carry_the_package_managers_code_a_reason_and_a_remediation() {
    let fixtures = [
        ("INSTALL_FAILED_VERSION_DOWNGRADE", "version_downgrade", TrailErrorCode::InvalidArgument),
        ("INSTALL_FAILED_UPDATE_INCOMPATIBLE", "signature_mismatch", TrailErrorCode::InvalidArgument),
        ("INSTALL_FAILED_INSUFFICIENT_STORAGE", "insufficient_storage", TrailErrorCode::CapabilityUnavailable),
        ("INSTALL_FAILED_NO_MATCHING_ABIS", "no_matching_abis", TrailErrorCode::InvalidArgument),
        ("INSTALL_PARSE_FAILED_NOT_APK", "apk_unparseable", TrailErrorCode::InvalidArgument),
    ];
    for (adb_code, reason, code) in fixtures {
        let apk = artifact("apk", false);
        let executor = Executor::new([failed(
            install("0", &apk.path),
            "",
            &format!("adb: failed to install x.apk: Failure [{adb_code}: details]\n"),
        )]);

        let error = failure(provider(&executor).install_application(&apk.path).await);

        assert_eq!(error.code, code, "{adb_code}");
        assert!(has_detail(&error, "reason", reason), "{adb_code}");
        assert!(has_detail(&error, "adbCode", adb_code), "{adb_code}");
        assert!(error.detail_value("remediation").is_some(), "{adb_code}");
    }
}

#[tokio::test]
async fn install_resolves_the_package_id_from_the_apk_so_a_launch_can_follow() {
    let directory = tempfile::tempdir().unwrap();
    let apk = write_apk(directory.path(), "com.example.fromapk", true);
    let executor = Executor::new([
        ok(install("0", &apk), "Performing Streamed Install\nSuccess\n"),
        ok(adb(&["shell", "sync"]), ""),
    ]);

    let application_id = provider(&executor).install_application(&apk).await.unwrap();

    assert_eq!(application_id.as_deref(), Some("com.example.fromapk"));
}

#[tokio::test]
async fn an_install_failure_is_also_specific_when_the_apk_manifest_names_the_package() {
    let directory = tempfile::tempdir().unwrap();
    let apk = write_apk(directory.path(), "com.example.fromapk", false);
    let executor = Executor::new([failed(install("0", &apk), "", "Failure [INSTALL_FAILED_VERSION_DOWNGRADE]\n")]);

    let error = failure(provider(&executor).install_application(&apk).await);

    assert!(has_detail(&error, "applicationId", "com.example.fromapk"));
}

#[tokio::test]
async fn terminate_is_idempotent_for_an_installed_application_that_is_already_stopped() {
    let executor = Executor::new([
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(force_stop(SAMPLE), ""),
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(force_stop(SAMPLE), ""),
    ]);
    let provider = provider(&executor);

    provider.terminate_application(SAMPLE).await.unwrap();
    provider.terminate_application(SAMPLE).await.unwrap();

    assert_eq!(
        executor.arguments(),
        [package_path(SAMPLE), force_stop(SAMPLE), package_path(SAMPLE), force_stop(SAMPLE)]
    );
}

#[tokio::test]
async fn terminate_maps_a_silently_absent_package_before_force_stop() {
    let id = "com.example.Missing";
    let executor = Executor::new([failed(package_path(id), "", "")]);

    let error = failure(provider(&executor).terminate_application(id).await);

    assert_eq!(error.code, TrailErrorCode::ApplicationNotInstalled);
    assert_eq!(executor.arguments(), [package_path(id)]);
}

#[tokio::test]
async fn reset_force_stops_clears_data_with_native_confirmation_and_launches_in_order() {
    let executor = Executor::new([
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(force_stop(SAMPLE), ""),
        ok(clear(SAMPLE), "Success\n"),
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(resolve(SAMPLE), "com.example.Sample/.MainActivity\n"),
        ok(start(COMPONENT), "Status: ok\n"),
    ]);

    provider(&executor).reset_application(SAMPLE).await.unwrap();

    assert_eq!(
        executor.arguments(),
        [
            package_path(SAMPLE),
            force_stop(SAMPLE),
            clear(SAMPLE),
            package_path(SAMPLE),
            resolve(SAMPLE),
            start(COMPONENT),
        ]
    );
    assert!(executor.invocations().iter().all(|(command, timeout)| {
        *timeout == COMMAND_TIMEOUT && command.output_limit_bytes == COMMAND_OUTPUT_LIMIT
    }));
}

#[tokio::test]
async fn reset_short_circuits_when_data_clearing_lacks_the_native_success_marker() {
    let executor = Executor::new([
        ok(package_path(SAMPLE), INSTALLED_PACKAGE_PATH),
        ok(force_stop(SAMPLE), ""),
        ok(clear(SAMPLE), "Failed\n"),
    ]);

    let error = failure(provider(&executor).reset_application(SAMPLE).await);

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(executor.arguments(), [package_path(SAMPLE), force_stop(SAMPLE), clear(SAMPLE)]);
}

#[tokio::test]
async fn reset_short_circuits_on_the_first_failed_native_operation() {
    let executor = Executor::new([failed(package_path(SAMPLE), "", "error: device offline")]);

    let error = failure(provider(&executor).reset_application(SAMPLE).await);

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
    assert_eq!(executor.arguments(), [package_path(SAMPLE)]);
}

#[tokio::test]
async fn open_url_delegates_an_action_view_intent_with_structured_argv() {
    let url = "sample://profile?id=42";
    let executor = Executor::new([ok(open_url_arguments(url), "Status: ok\n")]);

    provider(&executor).open_url(url).await.unwrap();

    let (command, timeout) = executor.invocations().remove(0);
    assert_eq!(command.arguments, open_url_arguments(url));
    assert_eq!(command.output_limit_bytes, COMMAND_OUTPUT_LIMIT);
    assert_eq!(timeout, COMMAND_TIMEOUT);
}

#[tokio::test]
async fn a_url_with_shell_syntax_reaches_the_device_shell_as_one_quoted_word() {
    let shell = if cfg!(windows) {
        // Git for Windows ships a POSIX shell outside the default Windows search path.
        let git = std::process::Command::new("git").args(["var", "GIT_SHELL_PATH"]).output().unwrap();
        assert!(git.status.success(), "Git for Windows could not locate its shell");
        PathBuf::from(String::from_utf8(git.stdout).unwrap().trim())
    } else {
        PathBuf::from("/bin/sh")
    };
    for url in [
        "sample://p?a=1&b=2",
        "sample://p?x=1;reboot",
        "sample://p?x=$(id)",
        "sample://p?x=`id`",
        "sample://p?name=it's",
        "sample://p?q=a%20b",
        "sample://p#frag",
        "sample://p?q=a%20b|c>d",
    ] {
        let executor = Executor::new([ok(open_url_arguments(url), "Status: ok\n")]);

        provider(&executor).open_url(url).await.unwrap();

        let word = executor.arguments().remove(0).pop().unwrap();
        assert_eq!(word, AndroidShell::quote(url));
        // A POSIX shell reads exactly this word back, whatever it holds.
        let output = std::process::Command::new(&shell).arg("-c").arg(format!("printf '%s' {word}")).output().unwrap();
        assert!(output.status.success());
        assert_eq!(String::from_utf8(output.stdout).unwrap(), url);
    }
}

/// Opens `url` against one answer and returns the failure.
async fn open_url_failure(url: &str, outcome: Outcome) -> TrailError {
    let executor = Executor::new([Stub(open_url_arguments(url), outcome)]);
    failure(provider(&executor).open_url(url).await)
}

fn succeeded(stdout: &str, stderr: &str) -> Outcome {
    command_result(CommandTermination::Exited(0), stdout, stderr)
}

#[tokio::test]
async fn an_exit_zero_android_error_marker_is_still_a_native_failure() {
    let error =
        open_url_failure("sample://missing", succeeded("Error: Activity not started, unable to resolve Intent\n", ""))
            .await;

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(has_detail(&error, "operation", "open_url"));
}

#[tokio::test]
async fn an_activity_start_requires_an_exact_status_ok_confirmation() {
    let error =
        open_url_failure("sample://unconfirmed", succeeded("Starting: Intent { sample://unconfirmed }\n", "")).await;

    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
}

#[tokio::test]
async fn an_activity_start_maps_the_native_status_timeout_marker_to_a_retryable_timeout() {
    let error = open_url_failure("sample://timeout", succeeded("Status: timeout\n", "")).await;

    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.retryable);
}

#[tokio::test]
async fn native_failure_detection_combines_stderr_with_an_otherwise_successful_stdout() {
    let error = open_url_failure(
        "sample://stderr-error",
        succeeded("Status: ok\n", "Error: security policy rejected the intent\n"),
    )
    .await;

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    let native = error.detail_value("nativeError").unwrap();
    assert!(native.contains("security policy"));
    assert!(native.contains("Status: ok"));
}

#[tokio::test]
async fn an_incremental_install_that_ends_with_its_time_is_confirmed() {
    // What adb prints for an APK with its `.idsig` beside it.
    let apk = artifact("apk", false);
    let arguments = install("0", &apk.path);
    let executor = Executor::new([
        ok_with_stderr(
            arguments.clone(),
            "Serving...\nPerforming Incremental Install\nSuccess\nInstall command complete in 746 ms\n",
            "All files should be loaded. Notifying the device.\n",
        ),
        ok(adb(&["shell", "sync"]), ""),
    ]);

    provider(&executor).install_application(&apk.path).await.unwrap();

    assert_eq!(executor.arguments(), [arguments, adb(&["shell", "sync"])]);
}

#[tokio::test]
async fn install_reports_a_failure_even_when_adb_exits_well_and_prints_more_after_it() {
    for stdout in [
        "Serving...\nPerforming Incremental Install\nFailure [INSTALL_FAILED_INSUFFICIENT_STORAGE]\nInstall command complete in 90 ms\n",
        "Performing Incremental Install\nInstall command complete in 90 ms\n",
    ] {
        let apk = artifact("apk", false);
        let executor = Executor::new([ok(install("0", &apk.path), stdout)]);

        let error = failure(provider(&executor).install_application(&apk.path).await);

        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable, "{stdout}");
        assert_eq!(executor.arguments(), [install("0", &apk.path)]);
    }
}

#[tokio::test]
async fn install_rejects_success_like_text_that_is_not_the_exact_native_confirmation() {
    let apk = artifact("apk", false);
    let executor = Executor::new([ok(install("0", &apk.path), "Success (cached)\n")]);

    let error = failure(provider(&executor).install_application(&apk.path).await);

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn native_diagnostics_are_bounded_before_being_exposed() {
    let error =
        open_url_failure("sample://failure", command_result(CommandTermination::Exited(1), "", &"x".repeat(5_000)))
            .await;

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("nativeError").map(|text| text.chars().count()), Some(4_096));
}

#[tokio::test]
async fn adb_transport_markers_map_to_retryable_host_transport_failures_from_either_stream() {
    let fixtures = [
        ("", "error: device offline\n"),
        ("error: device unauthorized\n", ""),
        ("", "error: no devices/emulators found\n"),
    ];
    for (index, (stdout, stderr)) in fixtures.into_iter().enumerate() {
        let error = open_url_failure(
            &format!("sample://transport-error/{index}"),
            command_result(CommandTermination::Exited(1), stdout, stderr),
        )
        .await;

        assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
        assert!(error.retryable);
    }
}

#[tokio::test]
async fn a_signaled_adb_process_with_no_diagnostics_is_a_retryable_transport_failure() {
    let error = open_url_failure("sample://signaled", command_result(CommandTermination::Signaled(9), "", "")).await;

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
}

#[tokio::test]
async fn an_executor_timeout_maps_to_a_retryable_typed_timeout() {
    let error = open_url_failure("sample://executor-error", Outcome::Failure(CommandErrorKind::TimedOut)).await;

    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.retryable);
    assert!(has_detail(&error, "operation", "open_url"));
}

#[tokio::test]
async fn an_executor_subprocess_failure_maps_to_retryable_host_transport_unavailable() {
    let error = open_url_failure("sample://executor-error", Outcome::Failure(CommandErrorKind::SubprocessFailed)).await;

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
}

/// A minimal APK: a zip with the binary `AndroidManifest.xml` that names `package`.
fn write_apk(directory: &Path, package: &str, compress: bool) -> PathBuf {
    let manifest = axml(package);
    let data = if compress {
        let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
        encoder.write_all(&manifest).unwrap();
        zip("AndroidManifest.xml", &encoder.finish().unwrap(), 8, manifest.len())
    } else {
        zip("AndroidManifest.xml", &manifest, 0, manifest.len())
    };
    let apk = directory.join("app.apk");
    std::fs::write(&apk, data).unwrap();
    apk
}

fn le16(data: &mut Vec<u8>, value: u16) {
    data.extend_from_slice(&value.to_le_bytes());
}

fn le32(data: &mut Vec<u8>, value: u32) {
    data.extend_from_slice(&value.to_le_bytes());
}

fn zip(entry: &str, payload: &[u8], method: u16, uncompressed: usize) -> Vec<u8> {
    let name = entry.as_bytes();
    let mut local = Vec::new();
    le32(&mut local, 0x0403_4b50);
    for value in [20, 0, method, 0, 0] {
        le16(&mut local, value);
    }
    for value in [0, payload.len() as u32, uncompressed as u32] {
        le32(&mut local, value);
    }
    le16(&mut local, name.len() as u16);
    le16(&mut local, 0);
    local.extend_from_slice(name);
    local.extend_from_slice(payload);
    let mut central = Vec::new();
    le32(&mut central, 0x0201_4b50);
    for value in [20, 20, 0, method, 0, 0] {
        le16(&mut central, value);
    }
    for value in [0, payload.len() as u32, uncompressed as u32] {
        le32(&mut central, value);
    }
    for value in [name.len() as u16, 0, 0, 0, 0] {
        le16(&mut central, value);
    }
    le32(&mut central, 0);
    le32(&mut central, 0);
    central.extend_from_slice(name);
    let mut end = Vec::new();
    le32(&mut end, 0x0605_4b50);
    for value in [0, 0, 1, 1] {
        le16(&mut end, value);
    }
    le32(&mut end, central.len() as u32);
    le32(&mut end, local.len() as u32);
    le16(&mut end, 0);
    [local, central, end].concat()
}

/// Binary XML: a UTF-16 string pool and a root `<manifest package="...">` element.
fn axml(package: &str) -> Vec<u8> {
    string_attribute_element(["manifest", "package", package])
}

#[test]
fn instance_presentation_reads_a_literal_app_label_and_checks_attribute_width() {
    use trail_android::AndroidAPKPackageIdentifier;
    let mut app = string_attribute_element(["application", "label", "Example App"]);
    let result = AndroidAPKPackageIdentifier::presentation(&[], &app).unwrap();
    assert_eq!(result, (Some("Example App".into()), None));
    let width = app.len() - 56 + 26;
    app[width..width + 2].copy_from_slice(&u16::MAX.to_le_bytes());
    assert!(AndroidAPKPackageIdentifier::presentation(&[], &app).is_err());
    assert!(AndroidAPKPackageIdentifier::presentation(&[], &app[..app.len() - 1]).is_err());
}

fn string_attribute_element(strings: [&str; 3]) -> Vec<u8> {
    let mut pool = Vec::new();
    let mut offsets = Vec::new();
    for string in strings {
        offsets.push(pool.len() as u32);
        le16(&mut pool, string.encode_utf16().count() as u16);
        for unit in string.encode_utf16() {
            le16(&mut pool, unit);
        }
        le16(&mut pool, 0);
    }
    while pool.len() % 4 != 0 {
        pool.push(0);
    }
    let strings_start = 28 + strings.len() * 4;
    let mut chunk = Vec::new();
    le16(&mut chunk, 0x0001);
    le16(&mut chunk, 28);
    for value in [(strings_start + pool.len()) as u32, strings.len() as u32, 0, 0, strings_start as u32, 0] {
        le32(&mut chunk, value);
    }
    for offset in offsets {
        le32(&mut chunk, offset);
    }
    chunk.extend_from_slice(&pool);
    let mut element = Vec::new();
    le16(&mut element, 0x0102);
    le16(&mut element, 16);
    for value in [56, 1, 0xFFFF_FFFF, 0xFFFF_FFFF, 0] {
        le32(&mut element, value);
    }
    for value in [20, 20, 1, 0, 0, 0] {
        le16(&mut element, value);
    }
    for value in [0xFFFF_FFFF, 1, 2] {
        le32(&mut element, value);
    }
    le16(&mut element, 8);
    element.push(0);
    element.push(3);
    le32(&mut element, 2);
    let mut file = Vec::new();
    le16(&mut file, 0x0003);
    le16(&mut file, 8);
    le32(&mut file, (8 + chunk.len() + element.len()) as u32);
    [file, chunk, element].concat()
}
