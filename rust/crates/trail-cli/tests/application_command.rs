//! `trail app`.

use crate::support;

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use serde_json::json;
use support::{Harness, locked, parsed, run};
use trail_cli::environment::{ApplicationEnvironment, DaemonEnvironment};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    ApplicationIconAvailability, ApplicationIconDescriptor, ApplicationIconResult, ApplicationIconUnavailableReason,
    ApplicationLaunchOptions, ApplicationList, ApplicationOperation, ApplicationOperationReceipt, InstalledApplication,
    ResponseMetadata, SavedDeepLinkCollection, TrailProtocolVersion,
};

const DEVICE: &str = "ios-simulator:explicit";

#[derive(Default)]
struct Fake {
    harness: Harness,
    install_error: Option<TrailClientError>,
    installed_application_id: Option<&'static str>,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new(), ..Self::default() }
    }

    fn installing() -> Self {
        Self { installed_application_id: Some("com.example.Installed"), ..Self::new() }
    }

    fn failing_install(error: TrailClientError) -> Self {
        Self { install_error: Some(error), ..Self::new() }
    }
}

command_environment!(Fake);
unused_families!(Fake: LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

impl DaemonEnvironment for Fake {}

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "corr-app-cli".to_owned() }
}

fn receipt(operation: ApplicationOperation, application_id: Option<&str>) -> ApplicationOperationReceipt {
    ApplicationOperationReceipt {
        operation,
        device_id: DEVICE.to_owned(),
        application_id: application_id.map(str::to_owned),
        selected_application_id: Some("com.example.Sample".to_owned()),
        session_id: "session-app-cli".to_owned(),
        generation: 1,
        sequence: 1,
        metadata: metadata(),
    }
}

#[async_trait]
impl ApplicationEnvironment for Fake {
    async fn details(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        _include_data_size: bool,
    ) -> TrailClientResult<trail_client_models::ApplicationDetails> {
        assert_eq!(device_id, DEVICE);
        assert_eq!(application_id, Some("com.example.Sample"));
        Ok(serde_json::from_value(json!({
            "application": {"applicationID":"com.example.Sample", "name":"Sample", "isSystem":false},
            "buildType":"debug",
            "pushUnavailableReason":"push_requires_firebase",
            "urlSchemes":[], "linkDomains":[], "metadata":metadata()
        }))
        .unwrap())
    }

    async fn perform_notification(
        &self,
        device_id: &str,
        action: trail_client::NotificationAction,
    ) -> TrailClientResult<trail_client::NotificationReceipt> {
        let trail_client::NotificationAction::SendPush { application_id, title, body, data, payload } = action else {
            panic!("expected send_push")
        };
        if let Some(payload) = payload {
            assert!(title.is_none() && body.is_none() && data.is_none());
            assert_eq!(json!(payload), json!({"aps":{"alert":"Order ready"},"order":{"id":42}}));
        } else {
            assert_eq!(title.as_deref(), Some("Order ready"));
            assert_eq!(body.as_deref(), Some("Collect your order"));
            assert_eq!(data, Some([("order".to_owned(), "42".to_owned())].into()));
        }
        Ok(trail_client::NotificationReceipt {
            operation: "send_push".to_owned(),
            device_id: device_id.to_owned(),
            application_id: Some(application_id),
            notifications_allowed: None,
        })
    }

    async fn list(&self, device_id: &str) -> TrailClientResult<ApplicationList> {
        self.harness.record(format!("list:{device_id}"));
        Ok(ApplicationList {
            applications: vec![InstalledApplication {
                application_id: "com.example.Sample".to_owned(),
                name: "Sample".to_owned(),
                is_system: false,
                bundle_path: None,
                version: None,
                build: None,
            }],
            selected_application_id: Some("com.example.Sample".to_owned()),
            metadata: metadata(),
        })
    }

    async fn install(&self, _device_id: &str, _bundle: &Path) -> TrailClientResult<ApplicationOperationReceipt> {
        match &self.install_error {
            Some(error) => Err(error.clone()),
            None => Ok(receipt(ApplicationOperation::Install, self.installed_application_id)),
        }
    }

    async fn launch(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        options: ApplicationLaunchOptions,
    ) -> TrailClientResult<ApplicationOperationReceipt> {
        self.harness.record(format!(
            "launch:{device_id}:{}:{}:{}",
            application_id.unwrap_or("<selected>"),
            options.relaunch,
            options.arguments.join(",")
        ));
        Ok(receipt(ApplicationOperation::Launch, application_id))
    }

    async fn icon(&self, _device_id: &str, application_id: &str) -> TrailClientResult<ApplicationIconResult> {
        let declared = application_id == "com.example.Sample";
        Ok(ApplicationIconResult {
            descriptor: ApplicationIconDescriptor {
                application_id: application_id.to_owned(),
                availability: if declared {
                    ApplicationIconAvailability::Available {}
                } else {
                    ApplicationIconAvailability::Unavailable {
                        reason: ApplicationIconUnavailableReason::IconNotDeclared,
                    }
                },
                media_type: Some("image/png".to_owned()),
                byte_count: 3,
                sha256: None,
                revision: None,
            },
            data: declared.then(|| vec![1, 2, 3]),
            metadata: metadata(),
        })
    }

    async fn save_deep_link(
        &self,
        application_id: &str,
        name: &str,
        url: &str,
    ) -> TrailClientResult<SavedDeepLinkCollection> {
        self.harness.record(format!("{application_id} {name} {url}"));
        Ok(SavedDeepLinkCollection {
            application_id: application_id.to_owned(),
            links: Vec::new(),
            metadata: metadata(),
        })
    }
}

#[tokio::test]
async fn send_push_forwards_the_message_and_only_reports_simulator_acceptance() {
    let fake = Fake::new();
    let arguments = [
        "app",
        "send-push",
        "com.example.Sample",
        "--device",
        DEVICE,
        "--title",
        "Order ready",
        "--body",
        "Collect your order",
        "--data",
        r#"{"order":"42"}"#,
        "--json",
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let result = fake.harness.json();
    assert_eq!(result["command"], "app.send-push");
    assert_eq!(
        result["data"],
        json!({"operation": "send_push", "applicationId": "com.example.Sample", "deviceId": DEVICE})
    );
}

#[tokio::test]
async fn send_push_accepts_inline_json_and_a_relative_apns_file_without_echoing_the_document() {
    let source = r#"{"aps":{"alert":"Order ready"},"order":{"id":42}}"#;
    let name = format!("{}.apns", uuid::Uuid::new_v4());
    let path = std::env::temp_dir().join(&name);
    std::fs::write(&path, source).unwrap();
    for document in [source.to_owned(), format!("@{name}")] {
        let mut fake = Fake::new();
        fake.harness.current_directory = std::env::temp_dir();
        let args = ["app", "send-push", "com.example.Sample", "--device", DEVICE, "--payload", &document, "--json"];
        assert_eq!(run(&fake, &args).await, 0, "{}", fake.harness.errors());
        let receipt = fake.harness.json();
        assert_eq!(receipt["data"]["operation"], "send_push");
        assert!(!receipt.to_string().contains("Order ready"));
        assert!(!receipt.to_string().contains(&name));
    }
    std::fs::remove_file(path).unwrap();
}

#[tokio::test]
async fn send_push_rejects_invalid_documents_and_mixed_inputs_before_dispatch() {
    let context = trail_args::Context { columns: 80, shell: None };
    for (extra, expected) in [
        (vec!["--payload", "@"], "Provide a file name"),
        (vec!["--payload", "[1]"], "expects a JSON object"),
        (vec!["--payload", "{private"], "expects a JSON object"),
        (vec!["--payload", "@missing.apns"], "Cannot read missing.apns"),
        (vec!["--payload", "{}", "--body", "private"], "Use --payload without"),
        (vec!["--payload", "{}", "--data", "{}"], "Use --payload without"),
    ] {
        let fake = Fake::new();
        let mut args = vec!["app", "send-push", "com.example.Sample", "--device", DEVICE];
        args.extend(extra);
        let arguments: Vec<_> = args.into_iter().map(str::to_owned).collect();
        let command = trail_args::parse(&trail_cli::TrailCommand::command(), &arguments, &context).unwrap();
        let trail_cli::CommandFailure::Usage(message) = command.run(&fake).await.unwrap_err() else {
            panic!("expected a usage error");
        };
        assert!(message.contains(expected), "unexpected usage diagnostic: {message}");
        assert!(!message.contains("private"));
    }
}

#[tokio::test]
async fn app_info_explains_a_known_push_restriction_in_text_and_json() {
    let text = Fake::new();
    let args = ["app", "info", "com.example.Sample", "--device", DEVICE];
    assert_eq!(run(&text, &args).await, 0, "{}", text.harness.errors());
    assert!(text.harness.output().contains("Install a build with Firebase Cloud Messaging enabled."));
    let json = Fake::new();
    let mut args = args.to_vec();
    args.push("--json");
    assert_eq!(run(&json, &args).await, 0, "{}", json.harness.errors());
    assert_eq!(json.harness.json()["data"]["pushUnavailableReason"], "push_requires_firebase");
}

#[tokio::test]
async fn app_list_uses_shared_device_precedence_and_emits_the_selected_app() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["app", "list", "--device", DEVICE, "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), [format!("list:{DEVICE}")]);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("app.list"));
    assert_eq!(envelope["data"]["selectedApplicationId"], json!("com.example.Sample"));
}

#[tokio::test]
async fn app_launch_forwards_the_selected_fallback_relaunch_and_repeated_arguments() {
    let fake = Fake::new();
    let arguments = ["app", "launch", "--relaunch", "--arg", "--uitest", "--arg", "value", "--device", DEVICE];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), [format!("launch:{DEVICE}:<selected>:true:--uitest,value")]);
    assert_eq!(fake.harness.output(), "launch completed com.example.Sample\n");
}

#[tokio::test]
async fn app_install_launch_installs_then_launches_the_installed_application_and_prints_both() {
    let fake = Fake::installing();
    let arguments = ["app", "install", "/tmp/Sample.app", "--launch", "--json", "--device", DEVICE];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), [format!("launch:{DEVICE}:com.example.Installed:false:")]);
    // Brief: the launch that came back, which names the application.
    assert_eq!(
        fake.harness.json()["data"],
        json!({"operation": "launch", "app": "com.example.Installed", "completed": true})
    );
}

#[test]
fn app_commands_no_longer_take_detail() {
    assert_eq!(parsed(&["app", "launch", "--detail", "full", "--device", DEVICE]).unwrap_err().code, 64);
}

#[tokio::test]
async fn app_launch_json_answers_the_application_brief_by_default() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["app", "launch", "--json", "--device", DEVICE]).await, 0);
    let data = fake.harness.json()["data"].clone();
    let mut keys: Vec<&String> = data.as_object().unwrap().keys().collect();
    keys.sort();
    assert_eq!(keys, ["app", "completed", "operation"]);
}

#[tokio::test]
async fn app_install_launch_prints_one_line_per_receipt() {
    let fake = Fake::installing();
    let arguments = ["app", "install", "/tmp/Sample.app", "--launch", "--device", DEVICE];
    assert_eq!(run(&fake, &arguments).await, 0);
    assert_eq!(fake.harness.output(), "launch completed com.example.Installed\n");
}

#[tokio::test]
async fn app_install_without_launch_does_not_launch() {
    let fake = Fake::installing();
    assert_eq!(run(&fake, &["app", "install", "/tmp/Sample.app", "--device", DEVICE]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn a_failure_the_client_has_guidance_for_prints_it_in_cli_commands_after_the_error() {
    let fake = Fake::failing_install(TrailClientError::new(TrailClientErrorCode::DeviceAmbiguous, "raw daemon text"));
    assert_ne!(run(&fake, &["app", "install", "/tmp/Sample.app"]).await, 0);
    let errors = fake.harness.errors();
    for expected in [
        "error [device_ambiguous]: raw daemon text",
        "next: More than one device is running",
        "trail devices list",
        "--device",
    ] {
        assert!(errors.contains(expected), "{expected}: {errors}");
    }
    assert!(!errors.contains("list_devices"), "{errors}");
}

#[tokio::test]
async fn a_failure_without_guidance_prints_no_next_line() {
    let fake = Fake::failing_install(TrailClientError::new(TrailClientErrorCode::Internal, "boom"));
    assert_ne!(run(&fake, &["app", "install", "/tmp/Sample.app", "--device", DEVICE]).await, 0);
    let errors = fake.harness.errors();
    assert!(errors.contains("error [internal]: boom"), "{errors}");
    assert!(!errors.contains("next:"), "{errors}");
}

#[tokio::test]
async fn a_failure_prints_its_detail_evidence_as_compact_lines_and_never_the_sensitive_keys() {
    let error = TrailClientError::new(TrailClientErrorCode::Internal, "boom")
        .detail("cause", "runner died")
        .detail("swipes", "3")
        .detail("selector", "Password123")
        .detail("remediation", "run doctor");
    let fake = Fake::failing_install(error);
    assert_ne!(run(&fake, &["app", "install", "/tmp/Sample.app", "--device", DEVICE]).await, 0);
    let errors = fake.harness.errors();
    assert!(errors.contains("\n  cause: runner died\n"), "{errors}");
    assert!(errors.contains("\n  swipes: 3\n"), "{errors}");
    assert!(!errors.contains("Password123"), "{errors}");
    assert!(!errors.contains("  remediation:"), "{errors}");
    assert!(errors.contains("remediation: run doctor"), "{errors}");
}

#[test]
fn app_help_uses_platform_neutral_artifact_and_identifier_language() {
    let help = |command| parsed(&["app", command, "--help"]).unwrap_err().stdout;
    let install = help("install");
    let launch = help("launch");
    // One artifact argument for every platform; help may wrap, so check the parts.
    assert!(install.contains("local application artifact"), "{install}");
    for artifact in [".app", ".ipa", ".apk"] {
        assert!(install.contains(artifact), "{artifact}: {install}");
    }
    assert!(launch.contains("Application identifier."), "{launch}");
    assert!(!launch.contains("bundle identifier"), "{launch}");
}

#[tokio::test]
async fn app_icon_output_writes_the_image_and_fails_without_an_image() {
    let mut fake = Fake::new();
    fake.harness.variables.insert("TRAIL_DEVICE".to_owned(), "7639d677".to_owned());
    fake.harness.current_directory = PathBuf::from("/work");
    assert_eq!(run(&fake, &["app", "icon", "com.example.Sample", "--output", "icon.png"]).await, 0);
    assert_ne!(run(&fake, &["app", "icon", "com.example.NoIcon", "--output", "none.png"]).await, 0);
    let written: Vec<(PathBuf, usize)> =
        locked(&fake.harness.files).iter().map(|(path, data, _)| (path.clone(), data.len())).collect();
    assert_eq!(written, [(PathBuf::from("/work/icon.png"), 3)]);
}

#[tokio::test]
async fn app_links_save_forwards_the_application_name_and_url() {
    let fake = Fake::new();
    let arguments =
        ["app", "links", "save", "com.example.Sample", "--name", "Checkout", "--url", "sample://checkout", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["com.example.Sample Checkout sample://checkout"]);
}
