use std::collections::VecDeque;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use plist::{Dictionary, Value};
use trail_application::{
    ApplicationIconAvailability, ApplicationIconLimits, ApplicationIconUnavailableReason, ApplicationLaunchOptions,
};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand,
};

use crate::application_provider::{IosSimulatorApplicationProvider, is_running, is_web_link};

const UDID: &str = "11111111-2222-3333-4444-555555555555";
const LIST_APPS_PLIST: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.example.Sample</key><dict>
    <key>CFBundleDisplayName</key><string>Sample</string>
    <key>ApplicationType</key><string>User</string>
    <key>Path</key><string>/Applications/Sample.app</string>
  </dict>
  <key>com.apple.Preferences</key><dict>
    <key>CFBundleName</key><string>Settings</string>
    <key>ApplicationType</key><string>System</string>
  </dict>
</dict></plist>
"#;
/// The same records as `simctl` prints them.
const OLD_STYLE_LIST_APPS_PLIST: &str = r#"{
    "com.example.Sample" =     {
        ApplicationType = User;
        CFBundleDisplayName = "Sample";
        CFBundleShortVersionString = 2;
        CFBundleVersion = 007;
        Path = "/Applications/Sample.app";
        SBAppTags =         (
        );
    };
    "com.apple.Preferences" =     {
        ApplicationType = System;
        CFBundleName = Settings;
    };
}
"#;

enum Outcome {
    Success(String),
    Failure(String),
    /// Stands in for `ditto -x`: copies a prepared tree into the destination argument.
    Extract(PathBuf),
}

fn success(output: &str) -> Outcome {
    Outcome::Success(output.to_owned())
}

#[derive(Default)]
struct Executor {
    outcomes: Mutex<VecDeque<Outcome>>,
    commands: Mutex<Vec<SimulatorCommand>>,
}

impl Executor {
    fn new(outcomes: impl IntoIterator<Item = Outcome>) -> Arc<Self> {
        Arc::new(Self { outcomes: Mutex::new(outcomes.into_iter().collect()), commands: Mutex::default() })
    }

    fn commands(&self) -> Vec<SimulatorCommand> {
        self.commands.lock().unwrap().clone()
    }

    fn arguments(&self) -> Vec<Vec<String>> {
        self.commands().into_iter().map(|command| command.arguments).collect()
    }
}

fn copy_tree(source: &Path, destination: &Path) -> std::io::Result<()> {
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let target = destination.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            fs::create_dir(&target)?;
            copy_tree(&entry.path(), &target)?;
        } else {
            fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}

#[async_trait]
impl SimulatorCommandExecuting for Executor {
    async fn run(&self, command: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        let destination = PathBuf::from(command.arguments.last().cloned().unwrap_or_default());
        self.commands.lock().unwrap().push(command);
        let (code, standard_output, standard_error) = match self.outcomes.lock().unwrap().pop_front().unwrap() {
            Outcome::Success(output) => (0, output, String::new()),
            Outcome::Failure(error) => (1, String::new(), error),
            Outcome::Extract(source) => {
                (i32::from(copy_tree(&source, &destination).is_err()), String::new(), String::new())
            }
        };
        Ok(SimulatorCommandResult {
            termination: SimulatorCommandTermination::Exited(code),
            standard_output,
            standard_error,
        })
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        panic!("application provider tests do not start commands")
    }
}

fn provider(executor: &Arc<Executor>) -> IosSimulatorApplicationProvider {
    IosSimulatorApplicationProvider::new(
        DeviceId::parse(&format!("ios-simulator:{UDID}")).unwrap(),
        "/usr/bin/xcrun",
        executor.clone(),
        None,
    )
}

fn list_apps_plist(bundle: &Path) -> String {
    let mut info = Dictionary::new();
    info.insert("CFBundleDisplayName".into(), "Sample".into());
    info.insert("ApplicationType".into(), "User".into());
    info.insert("Path".into(), bundle.display().to_string().into());
    let mut root = Dictionary::new();
    root.insert("com.example.Sample".into(), Value::Dictionary(info));
    let mut data = Vec::new();
    Value::Dictionary(root).to_writer_xml(&mut data).unwrap();
    String::from_utf8(data).unwrap()
}

fn png(suffix: &[u8]) -> Vec<u8> {
    [&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], suffix].concat()
}

#[tokio::test]
async fn lists_user_and_system_apps() {
    let executor = Executor::new([success(LIST_APPS_PLIST)]);
    let applications = provider(&executor).list_installed_applications().await.unwrap();

    let mut ids: Vec<&str> = applications.iter().map(|application| application.application_id.as_str()).collect();
    ids.sort_unstable();
    assert_eq!(ids, ["com.apple.Preferences", "com.example.Sample"]);
    let sample = applications.iter().find(|application| application.application_id == "com.example.Sample");
    assert!(!sample.unwrap().is_system);
    assert_eq!(executor.arguments()[0], ["simctl", "listapps", UDID]);
}

#[tokio::test]
async fn reads_the_old_style_list_with_numbers_as_text() {
    let executor = Executor::new([success(OLD_STYLE_LIST_APPS_PLIST)]);
    let applications = provider(&executor).list_installed_applications().await.unwrap();

    let sample = applications.iter().find(|application| application.application_id == "com.example.Sample").unwrap();
    assert_eq!(sample.name, "Sample");
    assert_eq!(sample.version.as_deref(), Some("2"));
    assert_eq!(sample.build.as_deref(), Some("007"));
    assert_eq!(sample.bundle_path.as_deref(), Some("/Applications/Sample.app"));
    assert_eq!(applications.len(), 2);
}

#[tokio::test]
async fn an_unreadable_list_is_a_protocol_mismatch() {
    let executor = Executor::new([success("( a )")]);
    let error = provider(&executor).list_installed_applications().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
    assert_eq!(error.message, "simctl listapps returned an invalid property list.");
}

#[test]
fn reads_a_running_app_from_the_guest_launchd_jobs() {
    let jobs = "PID\tStatus\tLabel\n\
        58563\t0\tUIKitApplication:com.apple.Preferences[5f57][rb-legacy]\n\
        -\t0\tUIKitApplication:com.example.Stopped[1a2b][rb-legacy]\n\
        58600\t0\tUIKitApplication:com.example.AppExtra[9c9c][rb-legacy]";
    assert!(is_running("com.apple.Preferences", jobs));
    assert!(!is_running("com.example.Stopped", jobs));
    assert!(!is_running("com.example.App", jobs));
    assert!(!is_running("com.example.Missing", jobs));
}

#[test]
fn only_a_web_link_is_a_universal_link() {
    assert!(is_web_link("https://example.com"));
    assert!(is_web_link("HTTP://example.com"));
    assert!(!is_web_link("myapp://checkin"));
    assert!(!is_web_link("prefs:root=General"));
}

#[tokio::test]
async fn maps_lifecycle_operations_to_simctl_commands() {
    let executor = Executor::new((0..7).map(|_| success("")));
    let provider = provider(&executor);

    provider.uninstall_application("com.example.Sample").await.unwrap();
    let options = ApplicationLaunchOptions { relaunch: true, arguments: vec!["--uitest".into()] };
    provider.launch_application("com.example.Sample", options).await.unwrap();
    provider.terminate_application("com.example.Sample").await.unwrap();
    provider.open_url("sample://profile").await.unwrap();

    assert_eq!(
        executor.arguments(),
        [
            vec!["simctl", "uninstall", UDID, "com.example.Sample"],
            vec!["simctl", "terminate", UDID, "com.example.Sample"],
            vec!["simctl", "launch", UDID, "com.example.Sample", "--uitest"],
            vec!["simctl", "terminate", UDID, "com.example.Sample"],
            vec!["simctl", "openurl", UDID, "sample://profile"],
        ]
    );
}

struct Bundle {
    root: tempfile::TempDir,
    path: PathBuf,
}

impl Bundle {
    fn new(icon_name: Option<&str>, icon: Option<Vec<u8>>) -> Self {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("Sample.app");
        fs::create_dir(&path).unwrap();
        let mut plist = Dictionary::new();
        plist.insert("CFBundleIdentifier".into(), "com.example.Sample".into());
        plist.insert("CFBundleDisplayName".into(), "Sample".into());
        plist.insert("CFBundleShortVersionString".into(), "1.2".into());
        plist.insert("CFBundleVersion".into(), "27".into());
        plist.insert("MinimumOSVersion".into(), "17.0".into());
        plist.insert("DTPlatformVersion".into(), "19.0".into());
        if let Some(name) = icon_name {
            let mut primary = Dictionary::new();
            primary.insert("CFBundleIconFiles".into(), Value::Array(vec![name.into()]));
            let mut icons = Dictionary::new();
            icons.insert("CFBundlePrimaryIcon".into(), Value::Dictionary(primary));
            plist.insert("CFBundleIcons".into(), Value::Dictionary(icons));
        }
        Value::Dictionary(plist).to_file_binary(path.join("Info.plist")).unwrap();
        if let Some(icon) = icon {
            fs::write(path.join("AppIcon60x60@3x.png"), icon).unwrap();
        }
        Self { root, path }
    }
}

#[test]
fn instance_uses_the_build_name_and_declared_bitmap_without_following_links() {
    let id = DeviceId::new(trail_base::DeviceNamespace::IosInstance, "a".repeat(32)).unwrap();
    let image = png(&[1]);
    let bundle = Bundle::new(Some("AppIcon60x60"), Some(image.clone()));
    let resolve = |path: &Path| crate::bundle_presentation(&id, path, "com.example.Sample").unwrap();

    let (details, icon) = resolve(&bundle.path);
    assert_eq!(details.application.name, "Sample");
    assert_eq!(details.application.version.as_deref(), Some("1.2"));
    assert_eq!(details.application.build.as_deref(), Some("27"));
    assert_eq!(details.minimum_os_version.as_deref(), Some("17.0"));
    assert_eq!(details.target_sdk_version.as_deref(), Some("19.0"));
    assert!(details.application.bundle_path.is_none());
    let (different, other_icon) = crate::bundle_presentation(&id, &bundle.path, "com.example.other").unwrap();
    assert!(different.application.version.is_none() && other_icon.data.is_none());
    assert_eq!(icon.data, Some(image));

    let linked = bundle.root.path().join("Linked.app");
    std::os::unix::fs::symlink(&bundle.path, &linked).unwrap();
    let (details, icon) = resolve(&linked);
    assert_eq!(details.application.name, "com.example.Sample");
    assert!(details.application.version.is_none() && icon.data.is_none());

    let empty = Bundle::new(None, None);
    std::os::unix::fs::symlink(bundle.path.join("AppIcon60x60@3x.png"), empty.path.join("AppIcon60x60@3x.png"))
        .unwrap();
    assert!(resolve(&empty.path).1.data.is_none());
}

#[tokio::test]
async fn reads_a_declared_bundle_icon() {
    let bundle = Bundle::new(Some("AppIcon60x60"), Some(png(&[1])));
    let executor = Executor::new([success(&list_apps_plist(&bundle.path))]);

    let icon = provider(&executor).application_icon("com.example.Sample").await.unwrap();

    assert_eq!(icon.descriptor.availability, ApplicationIconAvailability::Available);
    assert_eq!(icon.descriptor.media_type.as_deref(), Some("image/png"));
    assert_eq!(Some(icon.descriptor.byte_count), icon.data.as_ref().map(Vec::len));
    assert_eq!(icon.descriptor.sha256, icon.descriptor.revision);
    assert_eq!(executor.arguments(), [["simctl", "listapps", UDID]]);
}

#[tokio::test]
async fn changed_icon_metadata_invalidates_the_cache() {
    let bundle = Bundle::new(Some("AppIcon60x60"), Some(png(&[1])));
    let inventory = list_apps_plist(&bundle.path);
    let executor = Executor::new([success(&inventory), success(&inventory)]);
    let provider = provider(&executor);
    let first = provider.application_icon("com.example.Sample").await.unwrap();
    fs::write(bundle.path.join("AppIcon60x60@3x.png"), png(&[2, 3])).unwrap();

    let second = provider.application_icon("com.example.Sample").await.unwrap();

    assert_ne!(first.descriptor.revision, second.descriptor.revision);
    assert_ne!(first.data, second.data);
}

#[tokio::test]
async fn oversized_and_absent_icons_are_typed_unavailability() {
    let oversized =
        Bundle::new(Some("AppIcon60x60"), Some(vec![0x89; ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES + 1]));
    let missing = Bundle::new(None, None);
    let executor =
        Executor::new([success(&list_apps_plist(&oversized.path)), success(&list_apps_plist(&missing.path))]);
    let provider = provider(&executor);

    let oversized_icon = provider.application_icon("com.example.Sample").await.unwrap();
    let missing_icon = provider.application_icon("com.example.Sample").await.unwrap();

    let unavailable = ApplicationIconAvailability::Unavailable;
    assert_eq!(oversized_icon.descriptor.availability, unavailable(ApplicationIconUnavailableReason::PayloadTooLarge));
    assert_eq!(missing_icon.descriptor.availability, unavailable(ApplicationIconUnavailableReason::IconNotDeclared));
    assert_eq!(oversized_icon.data, None);
    assert_eq!(missing_icon.data, None);
    drop(oversized.root);
}

#[tokio::test]
async fn an_uninstalled_application_has_no_icon() {
    let executor = Executor::new([success(LIST_APPS_PLIST)]);
    let icon = provider(&executor).application_icon("com.example.Missing").await.unwrap();
    assert_eq!(
        icon.descriptor.availability,
        ApplicationIconAvailability::Unavailable(ApplicationIconUnavailableReason::ApplicationNotInstalled)
    );
}

#[tokio::test]
async fn terminate_is_idempotent_for_the_already_stopped_result() {
    let executor = Executor::new([Outcome::Failure(
        "The request was denied because the application is not currently running".into(),
    )]);
    provider(&executor).terminate_application("com.example.Sample").await.unwrap();
}

/// A simulator-or-device `Sample.app`, the same app extracted as `Payload/Sample.app`, and a
/// stand-in `.ipa` file (the fake executor "extracts" the prepared tree).
struct Fixture {
    root: tempfile::TempDir,
    application: PathBuf,
    extracted: PathBuf,
    archive: PathBuf,
}

impl Fixture {
    fn new(platform: &str) -> Self {
        let root = tempfile::tempdir().unwrap();
        let application = root.path().join("Sample.app");
        let extracted = root.path().join("extracted");
        let archive = root.path().join("Sample.ipa");
        let mut plist = Dictionary::new();
        plist.insert("CFBundleIdentifier".into(), "com.example.Sample".into());
        plist.insert("CFBundleSupportedPlatforms".into(), Value::Array(vec![platform.into()]));
        plist.insert("DTPlatformName".into(), platform.to_lowercase().into());
        for bundle in [&application, &extracted.join("Payload/Sample.app")] {
            fs::create_dir_all(bundle).unwrap();
            Value::Dictionary(plist.clone()).to_file_binary(bundle.join("Info.plist")).unwrap();
        }
        fs::write(&archive, "PK").unwrap();
        Self { root, application, extracted, archive }
    }
}

#[tokio::test]
async fn installs_a_simulator_app() {
    let fixture = Fixture::new("iPhoneSimulator");
    let executor = Executor::new([success("")]);

    let application_id = provider(&executor).install_application(&fixture.application).await.unwrap();

    assert_eq!(application_id.as_deref(), Some("com.example.Sample"));
    let path = fixture.application.display().to_string();
    assert_eq!(executor.arguments(), [["simctl", "install", UDID, path.as_str()]]);
}

#[tokio::test]
async fn installs_the_app_an_ipa_carries_under_payload() {
    let fixture = Fixture::new("iPhoneSimulator");
    let executor = Executor::new([Outcome::Extract(fixture.extracted.clone()), success("")]);

    let application_id = provider(&executor).install_application(&fixture.archive).await.unwrap();

    // Read from the extracted Payload app, before the extraction is removed.
    assert_eq!(application_id.as_deref(), Some("com.example.Sample"));
    let commands = executor.commands();
    assert_eq!(commands.len(), 2);
    assert_eq!(commands[0].executable, "/usr/bin/ditto");
    assert_eq!(commands[0].arguments[..3], ["-x".to_owned(), "-k".to_owned(), fixture.archive.display().to_string()]);
    let extraction = commands[0].arguments.last().unwrap();
    assert_eq!(commands[1].arguments[..3], ["simctl", "install", UDID]);
    assert_eq!(*commands[1].arguments.last().unwrap(), format!("{extraction}/Payload/Sample.app"));
    // The extraction is temporary: it is gone once the install returns.
    assert!(!Path::new(extraction).exists());
}

fn reason(error: &TrailError) -> Option<&str> {
    error.details.iter().find(|detail| detail.key == "reason").map(|detail| detail.value.as_str())
}

#[tokio::test]
async fn refuses_a_device_build_before_simctl() {
    let fixture = Fixture::new("iPhoneOS");
    let executor = Executor::new([Outcome::Extract(fixture.extracted.clone())]);
    let provider = provider(&executor);

    let bundle_error = provider.install_application(&fixture.application).await.unwrap_err();
    let archive_error = provider.install_application(&fixture.archive).await.unwrap_err();

    assert_eq!(bundle_error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(reason(&bundle_error), Some("device_build"));
    assert_eq!(reason(&archive_error), Some("device_build"));
    let executables: Vec<String> = executor.commands().into_iter().map(|command| command.executable).collect();
    assert_eq!(executables, ["/usr/bin/ditto"]);
}

#[tokio::test]
async fn names_what_is_wrong_with_an_artifact() {
    let fixture = Fixture::new("iPhoneSimulator");
    let empty = fixture.root.path().join("empty");
    fs::create_dir(&empty).unwrap();
    let executor = Executor::new([Outcome::Extract(empty)]);
    let provider = provider(&executor);

    let unsupported = provider.install_application(&fixture.root.path().join("Sample.apk")).await.unwrap_err();
    let missing = provider.install_application(&fixture.root.path().join("Missing.app")).await.unwrap_err();
    let without_application = provider.install_application(&fixture.archive).await.unwrap_err();

    assert_eq!(reason(&unsupported), Some("unsupported_artifact"));
    assert_eq!(reason(&missing), Some("artifact_missing"));
    assert_eq!(reason(&without_application), Some("archive_without_application"));
    assert!(!executor.arguments().iter().any(|arguments| arguments.iter().any(|argument| argument == "install")));
}

mod notifications {
    use super::*;
    use serde_json::{Value, json};
    use trail_application::{NotificationOperation, PushContent, PushFields, PushMessage};

    fn fields() -> PushFields {
        PushFields {
            title: Some("Order ready".into()),
            body: Some("Ada's café\n☕".into()),
            data: [("order".into(), "42".into())].into(),
        }
    }

    fn push(fields: PushFields) -> PushMessage {
        PushMessage { application_id: "com.example.Sample".into(), content: PushContent::Fields(fields) }
    }

    fn message() -> PushMessage {
        push(fields())
    }

    #[tokio::test]
    async fn a_complete_push_keeps_custom_types_and_only_uses_the_selected_app() {
        let executor = Executor::new([success(LIST_APPS_PLIST), success("Notification sent")]);
        let mut document = json!({
            "Simulator Target Bundle": "com.example.Sample",
            "aps": {"alert":{"title":"Original title","body":"Check the title"}, "mutable-content":1},
            "order":{"id":42,"tags":["ready","store"],"paid":true}
        });
        let message = PushMessage::new(
            "com.example.Sample".into(),
            None,
            None,
            None,
            Some(serde_json::from_value(document.clone()).unwrap()),
        )
        .unwrap();
        provider(&executor).perform_notification(&NotificationOperation::SendPush(message)).await.unwrap();
        let commands = executor.commands();
        assert_eq!(commands[1].arguments, ["simctl", "push", UDID, "com.example.Sample", "-"]);
        document.as_object_mut().unwrap().remove("Simulator Target Bundle");
        assert_eq!(serde_json::from_slice::<Value>(commands[1].standard_input.as_ref().unwrap()).unwrap(), document);
    }

    #[tokio::test]
    async fn only_the_named_app_receives_the_json_on_standard_input() {
        let executor = Executor::new([success(LIST_APPS_PLIST), success("Notification sent")]);
        let operation = NotificationOperation::SendPush(message());
        assert_eq!(provider(&executor).perform_notification(&operation).await, Ok(None));
        let commands = executor.commands();
        assert_eq!(commands.len(), 2);
        assert_eq!(commands[0].arguments, ["simctl", "listapps", UDID]);
        assert_eq!(commands[1].arguments, ["simctl", "push", UDID, "com.example.Sample", "-"]);
        assert_eq!(
            serde_json::from_slice::<Value>(commands[1].standard_input.as_ref().unwrap()).unwrap(),
            json!({"aps":{"alert":{"title":"Order ready","body":"Ada's café\n☕"}}, "order":"42"})
        );
    }

    #[tokio::test]
    async fn data_alone_requests_a_background_update() {
        let executor = Executor::new([success(LIST_APPS_PLIST), success("")]);
        let push = push(PushFields { title: None, body: None, ..fields() });
        let operation = NotificationOperation::SendPush(push);
        assert_eq!(provider(&executor).perform_notification(&operation).await, Ok(None));
        let commands = executor.commands();
        assert_eq!(
            serde_json::from_slice::<Value>(commands[1].standard_input.as_ref().unwrap()).unwrap(),
            json!({"aps":{"content-available":1}, "order":"42"})
        );
    }

    #[tokio::test]
    async fn a_background_refusal_suggests_an_alert_or_apns() {
        let executor = Executor::new([success(LIST_APPS_PLIST), Outcome::Failure("private text".into())]);
        let push = push(PushFields { title: None, body: None, ..fields() });
        let error = provider(&executor).perform_notification(&NotificationOperation::SendPush(push)).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert_eq!(error.detail_value("reason"), Some("push_background_rejected"));
        assert!(error.message.contains("background push"));
        assert!(error.message.contains("APNs"));
        assert!(!format!("{error:?}").contains("private text"));
    }

    #[tokio::test]
    async fn check_installation_before_reporting_notification_permission() {
        let executor = Executor::new([success(LIST_APPS_PLIST)]);
        let push = PushMessage { application_id: "com.example.missing".into(), ..message() };
        let error = provider(&executor).perform_notification(&NotificationOperation::SendPush(push)).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::ApplicationNotInstalled);
        assert_eq!(executor.arguments(), [["simctl", "listapps", UDID]]);
    }

    #[tokio::test]
    async fn the_authorization_error_has_a_remedy_and_no_native_output() {
        let failure = "Underlying error (domain=UNErrorDomain, code=2003): private text";
        let executor = Executor::new([success(LIST_APPS_PLIST), Outcome::Failure(failure.into())]);
        let error =
            provider(&executor).perform_notification(&NotificationOperation::SendPush(message())).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert_eq!(error.detail_value("reason"), Some("notifications_not_authorized"));
        assert!(error.message.contains("Settings > Notifications"));
        assert!(error.message.contains("may have processed"));
        assert!(!format!("{error:?}").contains("private text"));
        assert_eq!(executor.commands().len(), 2);
    }

    #[tokio::test]
    async fn invalid_messages_never_reach_the_simulator() {
        let executor = Executor::new([]);
        for push in [
            PushMessage { application_id: "--help".into(), ..message() },
            push(PushFields::default()),
            push(PushFields { body: Some("bad\0text".into()), ..fields() }),
            push(PushFields { data: [("aps".into(), "replace".into())].into(), ..fields() }),
            push(PushFields { data: [("Simulator Target Bundle".into(), "other".into())].into(), ..fields() }),
            push(PushFields { data: (0..101).map(|i| (i.to_string(), "x".into())).collect(), ..fields() }),
        ] {
            let operation = NotificationOperation::SendPush(push);
            let error = provider(&executor).perform_notification(&operation).await.unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        }
        assert!(executor.commands().is_empty());
    }

    #[tokio::test]
    async fn opening_notification_center_does_not_send_a_blind_gesture() {
        let executor = Executor::new([]);
        let error =
            provider(&executor).perform_notification(&NotificationOperation::OpenNotifications).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert_eq!(error.detail_value("capability"), Some("openNotifications"));
        assert!(executor.commands().is_empty());
    }
}
