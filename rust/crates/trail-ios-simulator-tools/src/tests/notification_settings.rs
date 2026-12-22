use std::collections::VecDeque;
use std::os::unix::fs::PermissionsExt as _;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tempfile::TempDir;
use trail_base::TrailErrorCode;
use trail_ios_guest::IosSimulatorGuestHelperResult;
use trail_ios_toolchain::SimulatorCommand;
use trail_tools::PermissionStatus;

use crate::permissions::notification_status_from;
use crate::tests::support::{ScriptedExecutor, configuration, exited, success, words};
use crate::{IosSimulatorNotificationSettingsController, IosSimulatorNotificationSettingsControlling};

const XCRUN: &str = "/usr/bin/xcrun-helper-test";

fn answer(exit_code: i32, output: &str, error: &str) -> IosSimulatorGuestHelperResult {
    IosSimulatorGuestHelperResult {
        exit_code: Some(exit_code),
        standard_output: output.to_owned(),
        standard_error: error.to_owned(),
    }
}

/// Answers the helper build (SDK, clang, codesign) and its runs; clang leaves an executable at its
/// `-o` path, as the real one would. Helper runs are answered in order; the last one repeats.
fn helper_executor(answers: &[(i32, &str)]) -> (Arc<ScriptedExecutor>, Arc<Mutex<String>>) {
    let entitlements = Arc::new(Mutex::new(String::new()));
    let seen = entitlements.clone();
    let mut answers: VecDeque<(i32, String)> =
        answers.iter().map(|(code, output)| (*code, (*output).to_owned())).collect();
    let executor = ScriptedExecutor::new(move |command: &SimulatorCommand| {
        let arguments = &command.arguments;
        if command.executable == "/clang" {
            if let Some(index) = arguments.iter().position(|a| a == "__entitlements") {
                *seen.lock().unwrap() = std::fs::read_to_string(&arguments[index + 2]).unwrap();
            }
            if let Some(index) = arguments.iter().position(|a| a == "-o") {
                let output = &arguments[index + 1];
                std::fs::write(output, "#!/bin/sh\n").unwrap();
                std::fs::set_permissions(output, std::fs::Permissions::from_mode(0o755)).unwrap();
            }
        }
        if *arguments == words(&["--sdk", "iphonesimulator", "--show-sdk-path"]) {
            return Ok(success("/sdk\n"));
        }
        if *arguments == words(&["--sdk", "iphonesimulator", "--find", "clang"]) {
            return Ok(success("/clang\n"));
        }
        if arguments.starts_with(&words(&["simctl", "spawn"])) && arguments.len() > 3 && arguments[3] != "launchctl" {
            let (code, output) = if answers.len() > 1 { answers.pop_front().unwrap() } else { answers[0].clone() };
            let error = if code == 0 { "" } else { "BulletinBoard did not answer" };
            return Ok(exited(code, &format!("{output}\n"), error));
        }
        Ok(success(""))
    });
    (executor, entitlements)
}

#[test]
fn the_helpers_answer_maps_to_a_permission_status() {
    use PermissionStatus as Status;
    let cases = [
        (r#"{"present":false}"#, Status::NotDetermined),
        (r#"{"present":true,"authorizationStatus":0}"#, Status::NotDetermined),
        (r#"{"present":true,"authorizationStatus":1}"#, Status::Denied),
        (r#"{"present":true,"authorizationStatus":2}"#, Status::Granted),
        (r#"{"present":true,"authorizationStatus":3}"#, Status::Granted),
        (r#"{"present":true,"authorizationStatus":4}"#, Status::Granted),
        (r#"{"present":true,"authorizationStatus":9}"#, Status::Unknown),
    ];
    for (output, expected) in cases {
        assert_eq!(notification_status_from(&answer(0, output, "")).unwrap(), expected, "{output}");
    }
}

#[test]
fn bulletin_board_not_answering_is_retryable_and_a_missing_api_is_not() {
    for (exit_code, retryable) in [(4, true), (3, false)] {
        let error = notification_status_from(&answer(exit_code, "", "no answer")).unwrap_err();
        assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
        assert_eq!(error.retryable, retryable);
        assert!(error.details.iter().any(|detail| detail.key == "settingHelper" && detail.value == "no answer"));
    }
    assert!(notification_status_from(&answer(0, "not json", "")).is_err());
}

#[tokio::test]
async fn the_helper_is_linked_with_the_settings_entitlement_and_run_in_the_guest() {
    let data = TempDir::new().unwrap();
    let (executor, entitlements) = helper_executor(&[(0, r#"{"present":true,"authorizationStatus":1}"#)]);
    let controller =
        IosSimulatorNotificationSettingsController::new(&configuration(data.path(), XCRUN), executor.clone());

    let status = controller
        .set_notification_status(PermissionStatus::Denied, "com.example.app", "Example", "SIM-UDID")
        .await
        .unwrap();
    // A second call reuses the built helper.
    controller.notification_status("com.example.app", "SIM-UDID").await.unwrap();

    assert_eq!(status, PermissionStatus::Denied);
    let commands = executor.commands();
    let clang: Vec<_> = commands.iter().filter(|command| command.executable == "/clang").collect();
    assert_eq!(clang.len(), 1);
    assert!(clang[0].arguments.iter().any(|a| a == "-sectcreate"));
    assert!(clang[0].arguments.iter().any(|a| a == "__entitlements"));
    assert!(entitlements.lock().unwrap().contains("<key>com.apple.bulletinboard.settings</key><true/>"));
    let spawns: Vec<_> =
        commands.iter().filter(|command| command.arguments.starts_with(&words(&["simctl", "spawn"]))).collect();
    assert_eq!(
        spawns.iter().map(|command| command.arguments[4..].to_vec()).collect::<Vec<_>>(),
        [words(&["set", "com.example.app", "1", "Example"]), words(&["status", "com.example.app"])]
    );
    assert!(spawns.iter().all(|command| command.arguments[2] == "SIM-UDID"));
}

#[tokio::test]
async fn taking_a_decision_back_removes_the_section_and_restarts_spring_board() {
    let data = TempDir::new().unwrap();
    let (executor, _) =
        helper_executor(&[(0, r#"{"present":true,"authorizationStatus":2}"#), (4, ""), (0, r#"{"present":false}"#)]);
    let controller = IosSimulatorNotificationSettingsController::with_dependencies(
        &configuration(data.path(), XCRUN),
        executor.clone(),
        Arc::new(|udid: &str| format!("/sim/{udid}/data").into()),
        Duration::from_millis(1),
    );

    let status = controller
        .set_notification_status(PermissionStatus::NotDetermined, "com.example.app", "Example", "SIM-UDID")
        .await
        .unwrap();

    assert_eq!(status, PermissionStatus::NotDetermined);
    let file = "/sim/SIM-UDID/data/Library/BulletinBoard/VersionedSectionInfo.plist";
    let steps: Vec<String> = executor
        .commands()
        .iter()
        .filter_map(|command| match command.executable.as_str() {
            "/usr/bin/chflags" => Some(format!("chflags {}", command.arguments.join(" "))),
            "/usr/libexec/PlistBuddy" => Some(format!("plistbuddy {}", command.arguments.join(" "))),
            XCRUN if command.arguments.starts_with(&words(&["simctl", "spawn"])) => {
                Some(if command.arguments[3] == "launchctl" {
                    "respring".to_owned()
                } else {
                    format!("helper {}", command.arguments[4])
                })
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        steps,
        [
            "helper status".to_owned(),
            format!("chflags nouchg {file}"),
            format!("plistbuddy -c Delete :sectionInfo:com.example.app {file}"),
            "respring".to_owned(),
            "helper status".to_owned(),
            "helper status".to_owned(),
        ]
    );
}

#[tokio::test]
async fn an_application_that_never_decided_is_left_alone() {
    let data = TempDir::new().unwrap();
    let (executor, _) = helper_executor(&[(0, r#"{"present":false}"#)]);
    let controller =
        IosSimulatorNotificationSettingsController::new(&configuration(data.path(), XCRUN), executor.clone());
    let status = controller
        .set_notification_status(PermissionStatus::NotDetermined, "com.example.app", "Example", "SIM-UDID")
        .await
        .unwrap();
    assert_eq!(status, PermissionStatus::NotDetermined);
    assert!(!executor.arguments().iter().any(|arguments| arguments.iter().any(|a| a == "launchctl")));
}
