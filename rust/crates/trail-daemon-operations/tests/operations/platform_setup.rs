//! The platform setup routes over the wire, with a provider that "downloads" until cancelled.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_base::{Buffering, DevicePlatform, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_daemon_operations::{OperationBody, OperationFailure, OperationReply};
use trail_device::{
    PlatformSetupEntry, PlatformSetupLicense, PlatformSetupPhase, PlatformSetupProgress, PlatformSetupProgressSink,
    PlatformSetupProvider, PlatformSetupReason, PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStatus,
    PlatformSetupStep, PlatformSetupStepKind,
};

use crate::support::{CORRELATION, Daemon};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

struct Provider {
    optional: bool,
    entry: Mutex<PlatformSetupEntry>,
    input: Mutex<Option<PlatformSetupRunInput>>,
}

impl Provider {
    fn new() -> Arc<Self> {
        let mut entry = PlatformSetupEntry::new(DevicePlatform::Ios, PlatformSetupStatus::NeedsAction);
        entry.reason = Some(PlatformSetupReason::RuntimeMissing);
        let mut download = PlatformSetupStep::new(PlatformSetupStepKind::Download);
        download.download_bytes = Some(9_000_000_000);
        download.peak_disk_bytes = Some(11_900_000_000);
        entry.plan = vec![
            download,
            PlatformSetupStep::new(PlatformSetupStepKind::Install),
            PlatformSetupStep::new(PlatformSetupStepKind::CreateDevice),
        ];
        Arc::new(Self { optional: false, entry: Mutex::new(entry), input: Mutex::default() })
    }

    fn optional() -> Arc<Self> {
        let entry = PlatformSetupEntry::new(DevicePlatform::Ios, PlatformSetupStatus::Ready);
        Arc::new(Self { optional: true, entry: Mutex::new(entry), input: Mutex::default() })
    }
}

#[async_trait]
impl PlatformSetupProvider for Provider {
    fn platform(&self) -> DevicePlatform {
        DevicePlatform::Ios
    }

    async fn detect(&self) -> PlatformSetupEntry {
        lock(&self.entry).clone()
    }

    fn optional_component(&self) -> Option<&'static str> {
        self.optional.then_some("app-instance")
    }

    fn supported_components(&self) -> Vec<String> {
        self.optional_component().into_iter().map(String::from).collect()
    }

    async fn detect_requested(&self, input: &PlatformSetupRunInput) -> TrailResult<PlatformSetupEntry> {
        let mut entry = self.detect().await;
        if self.optional && input.remove {
            let mut step = PlatformSetupStep::new(PlatformSetupStepKind::Remove);
            step.component = Some("app-instance".into());
            entry.plan = vec![step];
        }
        Ok(entry)
    }

    fn changes(&self) -> EventStream<()> {
        event_stream(Buffering::Newest(1)).1
    }

    async fn run(
        &self,
        _step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        *lock(&self.input) = Some(input);
        let mut update = PlatformSetupProgress::new(PlatformSetupPhase::Downloading);
        update.bytes_done = Some(10);
        update.bytes_total = Some(100);
        progress(update);
        std::future::pending().await
    }

    async fn license_text(&self, id: &str) -> TrailResult<String> {
        match id {
            "android-sdk-license" => Ok("Terms and conditions".to_owned()),
            _ => Err(TrailError::new(TrailErrorCode::TargetNotFound, "No such license.")),
        }
    }
}

const STEPS: [&str; 3] = ["download", "install", "create_device"];

fn kinds(plan: &Value) -> Vec<&str> {
    plan.as_array().unwrap().iter().map(|step| step["kind"].as_str().unwrap()).collect()
}

fn body(reply: OperationReply) -> Value {
    match reply {
        OperationReply { status: 200, body: OperationBody::Json(body), .. } => body,
        other => panic!("expected a JSON body, got {other:?}"),
    }
}

#[tokio::test]
async fn the_snapshot_answers_the_detected_entry_and_the_disk() {
    let daemon = Daemon::with_platform_setup(Provider::new());

    let snapshot = body(daemon.addressed("getPlatformSetup", &[], &[]).await.unwrap());

    let entry = &snapshot["platforms"][0];
    assert_eq!(snapshot["platforms"].as_array().unwrap().len(), 1);
    assert_eq!(entry["platform"], "ios");
    assert_eq!(entry["status"], "needs_action");
    assert_eq!(entry["reason"], "runtime_missing");
    assert_eq!(kinds(&entry["plan"]), STEPS);
    assert_eq!(snapshot["disk"]["freeBytes"], 100_000_000_000_i64);
    assert_eq!(snapshot["metadata"]["correlationId"], CORRELATION);
}

#[tokio::test]
async fn a_start_needs_confirmation_then_makes_one_job_that_a_cancel_ends() {
    let daemon = Daemon::with_platform_setup(Provider::new());

    let refused = daemon.refusal("startPlatformSetup", &json!({ "platform": "ios", "confirm": false })).await;
    assert_eq!(refused.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(refused.detail_value("downloadBytes"), Some("9000000000"));
    assert_eq!(refused.detail_value("steps"), Some("download,install,create_device"));

    let start = json!({ "platform": "ios", "confirm": true, "build": "24B114", "model": "type-id" });
    let job = daemon.json("startPlatformSetup", &start).await["job"].clone();
    assert_eq!(job["platform"], "ios");
    assert_eq!(job.get("outcome"), None);
    assert_eq!(kinds_of_names(&job["steps"]), STEPS);
    assert_eq!(daemon.json("startPlatformSetup", &start).await["job"]["id"], job["id"]);

    // Another request while this one runs is refused, never silently joined.
    let other = daemon.refusal("startPlatformSetup", &json!({ "platform": "ios", "confirm": true })).await;
    assert_eq!(other.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(other.detail_value("reason"), Some("setup_already_running"));

    let ended = daemon.json("cancelPlatformSetup", &json!({ "platform": "ios" })).await;
    assert_eq!(ended["job"]["id"], job["id"]);
    assert_eq!(ended["job"]["outcome"], "cancelled");
    let nothing = daemon.json("cancelPlatformSetup", &json!({ "platform": "android" })).await;
    assert_eq!(nothing.get("job"), None);
}

fn kinds_of_names(steps: &Value) -> Vec<&str> {
    steps.as_array().unwrap().iter().map(|step| step.as_str().unwrap()).collect()
}

#[tokio::test]
async fn removal_needs_an_explicit_confirmation_field() {
    let daemon = Daemon::with_platform_providers(vec![Provider::new(), Provider::optional()]);
    let request = json!({"platform":"ios", "component":"app-instance"});
    assert!(matches!(daemon.serve("removePlatformComponent", &request).await, Err(OperationFailure::RequestMismatch)));
}

#[tokio::test]
async fn removal_requires_confirmation_and_never_falls_back_to_the_platform_plan() {
    let daemon = Daemon::with_platform_providers(vec![Provider::new(), Provider::optional()]);
    let request = json!({"platform":"ios", "component":"app-instance", "confirm":false});
    let refusal = daemon.refusal("removePlatformComponent", &request).await;
    assert_eq!(refusal.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(refusal.detail_value("steps"), Some("remove"));
}

#[tokio::test]
async fn a_confirmed_removal_only_runs_the_optional_step() {
    let daemon = Daemon::with_platform_providers(vec![Provider::new(), Provider::optional()]);
    let request = json!({"platform":"ios", "component":"app-instance", "confirm":true});
    let response = daemon.json("removePlatformComponent", &request).await;
    assert_eq!(response["job"]["steps"], json!(["remove"]));
    // The platform's own setup is another job, and it has none.
    let nothing = daemon.json("cancelPlatformSetup", &json!({"platform":"ios"})).await;
    assert_eq!(nothing.get("job"), None);
    let entry = daemon.json("getPlatformSetup", &Value::Null).await["platforms"][0].clone();
    assert_eq!(entry.get("job"), None);
    assert_eq!(entry["componentJobs"][0]["id"], response["job"]["id"]);
    let ended = daemon.json("cancelPlatformSetup", &json!({"platform":"ios", "component":"app-instance"})).await;
    assert_eq!(ended["job"]["id"], response["job"]["id"]);
    assert_eq!(ended["job"]["outcome"], "cancelled");
}

#[tokio::test]
async fn removal_refuses_a_component_outside_the_optional_plan() {
    let daemon = Daemon::with_platform_setup(Provider::new());
    let request = json!({"platform":"ios", "component":"runtime", "confirm":true});
    assert_eq!(daemon.refusal("removePlatformComponent", &request).await.code, TrailErrorCode::InvalidArgument);
}

#[tokio::test]
async fn a_remote_caller_cannot_change_the_hosts_components() {
    let daemon = Daemon::with_platform_setup(Provider::new());
    for (operation, request) in [
        ("removePlatformComponent", json!({"platform":"ios","component":"app-instance","confirm":true})),
        ("startPlatformSetup", json!({"platform":"ios","components":["app-instance"],"confirm":true})),
    ] {
        let Err(OperationFailure::Trail(error)) = daemon.serve_remote(operation, &request).await else {
            panic!("{operation} must refuse a remote caller")
        };
        assert_eq!(error.code, TrailErrorCode::Forbidden);
    }
}

#[tokio::test]
async fn a_start_carries_the_accepted_licenses_and_the_system_version() {
    let provider = Provider::new();
    {
        let mut entry = lock(&provider.entry);
        let mut download = PlatformSetupStep::new(PlatformSetupStepKind::Download);
        download.component = Some("platform-tools".to_owned());
        entry.plan = vec![download];
        entry.licenses = vec![PlatformSetupLicense { id: "android-sdk-license".to_owned(), accepted: false }];
    }
    let daemon = Daemon::with_platform_setup(provider.clone());

    let refused = daemon.refusal("startPlatformSetup", &json!({ "platform": "ios", "confirm": true })).await;
    assert_eq!(refused.code, TrailErrorCode::LicenseRequired);
    assert_eq!(refused.detail_value("licenses"), Some("android-sdk-license"));

    let start = json!({
        "platform": "ios",
        "confirm": true,
        "acceptedLicenses": ["android-sdk-license"],
        "systemVersion": "36",
    });
    daemon.json("startPlatformSetup", &start).await;
    // The job runs in the daemon's own task.
    for _ in 0..10_000 {
        if lock(&provider.input).is_some() {
            break;
        }
        tokio::task::yield_now().await;
    }
    let input = lock(&provider.input).clone().unwrap();
    assert_eq!(input.accepted_licenses, ["android-sdk-license"]);
    assert_eq!(input.system_version.as_deref(), Some("36"));
    daemon.application.platform_setup().cancel_all_for_shutdown().await;
}

#[tokio::test]
async fn the_license_route_answers_the_text_and_an_unknown_id_is_not_found() {
    let daemon = Daemon::with_platform_setup(Provider::new());
    let license =
        async |id: &str| daemon.addressed("getPlatformSetupLicense", &[("id", id)], &[("platform", "ios")]).await;

    let found = body(license("android-sdk-license").await.unwrap());
    assert_eq!(found["id"], "android-sdk-license");
    assert_eq!(found["text"], "Terms and conditions");
    assert_eq!(found["metadata"]["correlationId"], CORRELATION);

    match license("nope").await {
        Err(OperationFailure::Trail(error)) => assert_eq!(error.code, TrailErrorCode::TargetNotFound),
        other => panic!("expected a refusal, got {other:?}"),
    }
}

#[tokio::test]
async fn detect_reads_the_provider_again() {
    let provider = Provider::new();
    let daemon = Daemon::with_platform_setup(provider.clone());
    daemon.addressed("getPlatformSetup", &[], &[]).await.unwrap();
    *lock(&provider.entry) = PlatformSetupEntry::new(DevicePlatform::Ios, PlatformSetupStatus::Ready);

    let snapshot = body(daemon.addressed("detectPlatformSetup", &[], &[]).await.unwrap());

    assert_eq!(snapshot["platforms"][0]["status"], "ready");
}
