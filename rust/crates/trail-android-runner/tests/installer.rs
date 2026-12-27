use crate::support;

use std::path::Path;
use std::time::Duration;

use support::{QueueRunner, failure, success};
use trail_android::command::{CommandErrorKind, CommandResult};
use trail_android_runner::{
    AndroidRunnerArtifact, AndroidRunnerArtifactIdentities, AndroidRunnerArtifactManifest, AndroidRunnerInstallOutcome,
    AndroidRunnerInstallReceipt, AndroidRunnerInstallTarget, AndroidRunnerInstaller, AndroidRunnerInstallerError,
    AndroidRunnerInstalling,
};

fn artifact(version_code: i64, root: &str) -> AndroidRunnerArtifact {
    let identities = AndroidRunnerArtifactIdentities::approved();
    AndroidRunnerArtifact::new(
        root,
        AndroidRunnerArtifactManifest {
            format_version: AndroidRunnerArtifactManifest::CURRENT_FORMAT_VERSION,
            artifact_generation: format!("generation-{version_code}"),
            build_identity: format!("build-{version_code}"),
            application_id: identities.application_id,
            instrumentation_runner: identities.instrumentation_runner,
            metadata_provider_authority: identities.metadata_provider_authority,
            protocol_major: identities.protocol_major,
            protocol_minor: identities.protocol_minor,
            version_code,
            version_name: format!("1.0.{version_code}"),
            apk: "runner.apk".to_owned(),
            apk_sha256: "a".repeat(64),
        },
        format!("cache-{version_code}"),
        Vec::new(),
    )
}

fn digest_output() -> String {
    format!("{}  /data/app/~~x/app.vivaz.trail.runner-y/base.apk\n", "a".repeat(64))
}

fn current_version(version: i64) -> CommandResult {
    success(&format!("package:app.vivaz.trail.runner versionCode:{version}\n"))
}

fn target(serial: &str, boot: &str, launch: Option<&str>) -> AndroidRunnerInstallTarget {
    AndroidRunnerInstallTarget::new(serial, boot, launch.map(str::to_owned)).unwrap()
}

async fn ensure(
    installer: &AndroidRunnerInstaller<QueueRunner>,
    target: &AndroidRunnerInstallTarget,
    adb: &str,
) -> Result<AndroidRunnerInstallReceipt, AndroidRunnerInstallerError> {
    installer
        .ensure_installed(&artifact(10, "/tmp/android-runner"), target, Path::new(adb), Duration::from_secs(60), false)
        .await
}

#[tokio::test]
async fn an_installed_compatible_version_stays_hot_for_the_same_boot() {
    let runner = QueueRunner::new([current_version(12), success(&digest_output())]);
    let installer = AndroidRunnerInstaller::new(runner.clone());
    let target = target("emulator-5554", "boot-a", None);
    let first = ensure(&installer, &target, "/sdk/adb").await.unwrap();
    let second = ensure(&installer, &target, "/sdk/adb").await.unwrap();
    assert_eq!(first.outcome, AndroidRunnerInstallOutcome::AlreadyInstalled);
    assert_eq!(second.outcome, AndroidRunnerInstallOutcome::AlreadyInstalled);
    assert_eq!(runner.commands().len(), 2);
}

#[tokio::test]
async fn a_new_boot_identity_and_an_invalidation_probe_again() {
    let runner = QueueRunner::new([
        current_version(10),
        success(&digest_output()),
        current_version(10),
        success(&digest_output()),
        current_version(10),
        success(&digest_output()),
    ]);
    let installer = AndroidRunnerInstaller::new(runner.clone());
    ensure(&installer, &target("emulator-5554", "boot-a", None), "adb").await.unwrap();
    ensure(&installer, &target("emulator-5554", "boot-b", None), "adb").await.unwrap();
    assert_eq!(runner.commands().len(), 4);
    installer.invalidate("emulator-5554").await;
    ensure(&installer, &target("emulator-5554", "boot-b", None), "adb").await.unwrap();
    assert_eq!(runner.commands().len(), 6);
}

#[tokio::test]
async fn a_snapshot_restore_keeps_the_boot_identity_but_a_new_launch_probes_again() {
    let runner = QueueRunner::new([current_version(10), success(&digest_output()), success(""), success("Success\n")]);
    let installer = AndroidRunnerInstaller::new(runner);
    let first = ensure(&installer, &target("emulator-5554", "boot-a", Some("100")), "adb").await.unwrap();
    // Same boot ID, another Emulator process: the restored disk has no Runner.
    let second = ensure(&installer, &target("emulator-5554", "boot-a", Some("200")), "adb").await.unwrap();
    assert_eq!(first.outcome, AndroidRunnerInstallOutcome::AlreadyInstalled);
    assert_eq!(second.outcome, AndroidRunnerInstallOutcome::Installed);
}

#[tokio::test]
async fn a_missing_package_installs_with_structured_arguments_and_keeps_a_spaced_apk_path() {
    let runner = QueueRunner::new([success(""), success("Success\n")]);
    let installer = AndroidRunnerInstaller::new(runner.clone());
    let receipt = installer
        .ensure_installed(
            &artifact(10, "/tmp/Trail Runner Artifact"),
            &target("emulator-5554", "boot", None),
            Path::new("/sdk/platform tools/adb"),
            Duration::from_secs(60),
            false,
        )
        .await
        .unwrap();
    let commands = runner.commands();
    assert_eq!(receipt.outcome, AndroidRunnerInstallOutcome::Installed);
    assert_eq!(commands.len(), 2);
    assert_eq!(commands[1].executable, Path::new("/sdk/platform tools/adb"));
    let apk = artifact(10, "/tmp/Trail Runner Artifact").apk_path().to_string_lossy().into_owned();
    assert_eq!(
        commands[1].arguments,
        ["-s", "emulator-5554", "install", "--user", "0", "-r", "-t", "-d", apk.as_str()]
    );
}

#[tokio::test]
async fn a_signature_conflict_uninstalls_the_owned_package_and_retries_once() {
    let runner = QueueRunner::new([
        success(""),
        failure("Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]"),
        success("Success\n"),
        success("Success\n"),
    ]);
    let installer = AndroidRunnerInstaller::new(runner.clone());
    let receipt = ensure(&installer, &target("emulator-5554", "boot", None), "adb").await.unwrap();
    let commands = runner.commands();
    assert_eq!(receipt.outcome, AndroidRunnerInstallOutcome::ReinstalledAfterSignatureConflict);
    assert_eq!(commands.len(), 4);
    assert_eq!(commands[2].arguments, ["-s", "emulator-5554", "uninstall", "--user", "0", "app.vivaz.trail.runner"]);
    assert_eq!(commands[3].arguments, commands[1].arguments);
}

#[tokio::test]
async fn unsupported_version_probing_falls_back_and_an_unknown_version_reinstalls() {
    let runner = QueueRunner::new([
        failure("Unknown option --show-versioncode"),
        success("package:app.vivaz.trail.runner\n"),
        success(&format!("{}  /data/app/x/base.apk\n", "b".repeat(64))),
        success("Success\n"),
    ]);
    let installer = AndroidRunnerInstaller::new(runner.clone());
    let receipt = ensure(&installer, &target("emulator-5554", "boot", None), "adb").await.unwrap();
    let commands = runner.commands();
    assert_eq!(receipt.outcome, AndroidRunnerInstallOutcome::Installed);
    assert_eq!(
        commands[1].arguments,
        ["-s", "emulator-5554", "shell", "pm", "list", "packages", "--user", "0", "app.vivaz.trail.runner"]
    );
    assert_eq!(commands[2].arguments[..5], ["-s", "emulator-5554", "shell", "sh", "-c"]);
}

#[tokio::test]
async fn a_matching_version_with_another_installed_digest_is_reinstalled() {
    let runner = QueueRunner::new([
        current_version(10),
        success(&format!("{}  /data/app/x/base.apk\n", "c".repeat(64))),
        success("Success\n"),
    ]);
    let installer = AndroidRunnerInstaller::new(runner.clone());
    let receipt = ensure(&installer, &target("emulator-5554", "boot", None), "adb").await.unwrap();
    assert_eq!(receipt.outcome, AndroidRunnerInstallOutcome::Installed);
    assert_eq!(runner.commands().len(), 3);
}

#[tokio::test]
async fn an_unreadable_or_malformed_installed_digest_reinstalls_instead_of_trusting_the_app() {
    for digest in [failure("sha256sum: not found"), success("not-a-digest\n"), success("")] {
        let runner = QueueRunner::new([current_version(10), digest, success("Success\n")]);
        let installer = AndroidRunnerInstaller::new(runner);
        let receipt = ensure(&installer, &target("emulator-5554", "boot", None), "adb").await.unwrap();
        assert_eq!(receipt.outcome, AndroidRunnerInstallOutcome::Installed);
    }
}

#[tokio::test]
async fn the_digest_probe_is_one_quoted_word_reads_base_apk_and_runs_once_per_boot() {
    let runner = QueueRunner::new([current_version(10), success(&digest_output())]);
    let installer = AndroidRunnerInstaller::new(runner.clone());
    let target = target("emulator-5554", "boot", None);
    for _ in 0..3 {
        ensure(&installer, &target, "adb").await.unwrap();
    }
    let commands = runner.commands();
    assert_eq!(commands.len(), 2);
    let probe = &commands[1].arguments;
    assert_eq!(probe.len(), 6);
    assert!(probe[5].contains("pm path --user 0 app.vivaz.trail.runner"));
    assert!(probe[5].contains("sha256sum"));
    assert!(probe[5].starts_with('\'') && probe[5].ends_with('\''));
}

#[tokio::test]
async fn a_secondary_current_user_is_named_in_the_probe_the_install_and_the_uninstall() {
    let runner = QueueRunner::with_user(
        [
            success(""),
            failure("Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]"),
            success("Success\n"),
            success("Success\n"),
        ],
        "10\n",
    );
    let installer = AndroidRunnerInstaller::new(runner.clone());
    ensure(&installer, &target("TESTSERIAL01", "boot", None), "adb").await.unwrap();
    let commands = runner.commands();
    assert_eq!(runner.user_queries(), [["-s", "TESTSERIAL01", "shell", "am", "get-current-user"]]);
    assert_eq!(
        commands[0].arguments,
        [
            "-s",
            "TESTSERIAL01",
            "shell",
            "cmd",
            "package",
            "list",
            "packages",
            "--user",
            "10",
            "--show-versioncode",
            "app.vivaz.trail.runner",
        ]
    );
    assert_eq!(commands[1].arguments[..5], ["-s", "TESTSERIAL01", "install", "--user", "10"]);
    assert_eq!(commands[2].arguments, ["-s", "TESTSERIAL01", "uninstall", "--user", "10", "app.vivaz.trail.runner"]);
    assert_eq!(commands[3].arguments, commands[1].arguments);
}

#[tokio::test]
async fn a_user_the_shell_may_not_access_is_its_own_diagnostic() {
    let denied = "java.lang.SecurityException: Shell does not have permission to access user 150";
    let runner = QueueRunner::with_user([failure(denied), failure(denied)], "150\n");
    let installer = AndroidRunnerInstaller::new(runner);
    let error = ensure(&installer, &target("TESTSERIAL01", "boot", None), "adb").await.unwrap_err();
    assert_eq!(error.diagnostic().code, "android_runner_user_access_denied");
    assert!(error.diagnostic().fields.iter().any(|field| field.key == "androidUser" && field.value == "150"));
}

#[tokio::test]
async fn any_other_probe_failure_keeps_the_generic_diagnostic() {
    let runner = QueueRunner::new([failure("error: closed"), failure("error: closed")]);
    let installer = AndroidRunnerInstaller::new(runner);
    let error = ensure(&installer, &target("TESTSERIAL01", "boot", None), "adb").await.unwrap_err();
    assert_eq!(error.diagnostic().code, "android_runner_install_probe_failed");
}

#[tokio::test]
async fn a_transport_failure_is_a_typed_diagnostic_without_the_cause() {
    let installer = AndroidRunnerInstaller::new(QueueRunner::failing(CommandErrorKind::TimedOut));
    let error = ensure(&installer, &target("emulator-5554", "boot", None), "adb").await.unwrap_err();
    assert_eq!(error.diagnostic().code, "android_runner_adb_execution_failed");
    assert!(!error.diagnostic().fields.iter().any(|field| field.value.contains("sensitive-details")));
}
