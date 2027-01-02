//! Platform setup and optional components.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api as api;
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;

use crate::tools::daemon::{model, tool};
use crate::tools::more_support::{Log, Session};

const GET: &str = "get_platform_setup";
const START: &str = "start_platform_setup";
const REMOVE: &str = "remove_platform_component";
const CANCEL: &str = "cancel_platform_setup";

struct Client {
    snapshot: Value,
    reads: Mutex<usize>,
    starts: Log<TrailPlatformSetupStart>,
    removals: Log<(DevicePlatform, String, bool)>,
    cancels: Log<(api::DevicePlatform, Option<String>)>,
}

fn job() -> Value {
    json!({
        "id": "job-1",
        "platform": "ios",
        "steps": ["download"],
        "phase": "preparing",
        "consecutiveFailures": 0,
        "startedAt": "1970-01-01T00:00:00Z",
        "updatedAt": "1970-01-01T00:00:00Z",
        "resumable": false,
    })
}

fn snapshot(running: bool, licenses: Value) -> Value {
    let mut entry = json!({
        "platform": "ios",
        "status": "needs_action",
        "reason": "runtime_missing",
        "plan": [
            { "kind": "download", "downloadBytes": 8_300_000_000_u64, "peakDiskBytes": 12_000_000_000_u64 },
            { "kind": "create_device" },
        ],
        "licenses": licenses,
        "components": [],
    });
    if running {
        entry["job"] = job();
    }
    json!({ "platforms": [entry], "disk": { "freeBytes": 100_000_000_000_u64, "volume": "Macintosh HD" } })
}

fn client_with(snapshot: Value) -> Arc<Client> {
    Arc::new(Client {
        snapshot,
        reads: Mutex::new(0),
        starts: Log::default(),
        removals: Log::default(),
        cancels: Log::default(),
    })
}

fn client() -> Arc<Client> {
    client_with(snapshot(false, json!([])))
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        *self.reads.lock().unwrap() += 1;
        Ok(model(self.snapshot.clone()))
    }

    async fn detect_platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        Ok(model(self.snapshot.clone()))
    }

    async fn start_platform_setup(&self, start: TrailPlatformSetupStart) -> TrailClientResult<TrailPlatformSetupJob> {
        self.starts.push(start);
        Ok(model(job()))
    }

    async fn remove_platform_component(
        &self,
        platform: DevicePlatform,
        component: String,
        confirm: bool,
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        self.removals.push((platform, component, confirm));
        let mut response = job();
        response["platform"] = json!(platform);
        response["steps"] = json!(["remove"]);
        Ok(model(response))
    }

    async fn platform_setup_license(
        &self,
        _platform: api::DevicePlatform,
        id: &str,
    ) -> TrailClientResult<TrailPlatformSetupLicenseText> {
        Ok(TrailPlatformSetupLicenseText { id: id.into(), text: "text".into() })
    }

    async fn cancel_platform_setup(
        &self,
        platform: api::DevicePlatform,
        component: Option<String>,
    ) -> TrailClientResult<Option<TrailPlatformSetupJob>> {
        self.cancels.push((platform, component));
        Ok(Some(model(job())))
    }
}

fn request(platform: DevicePlatform, confirm: bool) -> TrailPlatformSetupStart {
    TrailPlatformSetupStart {
        platform,
        confirm,
        build: None,
        model: None,
        accepted_licenses: Vec::new(),
        system_version: None,
        device_name: None,
        components: Vec::new(),
    }
}

async fn session(client: &Arc<Client>) -> Session {
    Session::start(client.clone(), None).await
}

#[tokio::test]
async fn a_component_in_use_says_to_discard_its_app_instances() {
    let mut snapshot = snapshot(true, json!([]));
    let mut job = job();
    job["steps"] = json!(["remove"]);
    job["component"] = json!("app-instance");
    job["outcome"] = json!({ "failed": { "_0": "in_use" } });
    snapshot["platforms"][0]["componentJobs"] = json!([job]);
    let client = client_with(snapshot);
    let result = session(&client).await.call(GET, json!({ "operation": "status" })).await;
    assert_eq!(result.output()["platforms"][0]["componentJobs"][0]["outcome"]["failed"]["_0"], "in_use");
    let text = result.text();
    assert!(text.contains("discard_instance"), "{text}");
}

#[tokio::test]
async fn status_answers_inside_the_schema() {
    let client = client();
    let result = session(&client).await.call(GET, json!({ "operation": "status" })).await;
    assert_eq!(result.output()["platforms"].as_array().map(Vec::len), Some(1));
}

#[tokio::test]
async fn start_without_confirm_returns_the_plan_and_starts_nothing() {
    let client = client();
    let result = session(&client).await.call(START, json!({ "platform": "ios" })).await;
    let answer = result.output();
    assert_eq!(answer["confirmationRequired"], true);
    assert_eq!(answer["started"], false);
    let message = answer["message"].as_str().unwrap();
    assert!(message.contains("confirm: true"));
    assert!(message.contains("8.3 GB"));
    assert_eq!(client.starts.entries(), []);
}

#[tokio::test]
async fn start_with_confirm_returns_the_job_at_once_and_passes_the_options() {
    let client = client();
    let arguments = json!({
        "platform": "ios", "confirm": true, "build": "24A100", "model": "type",
        "acceptLicenses": ["a"], "systemVersion": "36",
    });
    let result = session(&client).await.call(START, arguments).await;
    assert_eq!(result.output()["started"], true);
    assert_eq!(result.output()["job"]["id"], "job-1");
    assert_eq!(
        client.starts.entries(),
        [TrailPlatformSetupStart {
            build: Some("24A100".into()),
            model: Some("type".into()),
            accepted_licenses: vec!["a".into()],
            system_version: Some("36".into()),
            ..request(DevicePlatform::Ios, true)
        }]
    );
}

#[tokio::test]
async fn components_go_to_the_daemon_as_a_narrower_plan() {
    let client = client();
    let arguments = json!({ "platform": "android", "confirm": true, "components": ["platform-tools"] });
    let result = session(&client).await.call(START, arguments).await;
    assert_eq!(result.output()["started"], true);
    assert_eq!(
        client.starts.entries(),
        [TrailPlatformSetupStart {
            components: vec!["platform-tools".into()],
            ..request(DevicePlatform::Android, true)
        }]
    );
}

#[tokio::test]
async fn optional_component_status_includes_the_source_and_license() {
    let mut state = snapshot(false, json!([]));
    let components = json!([{"id":"app-instance","installed":false,"distribution":{
        "version":"1.2","downloadBytes":320_000_000,"source":"https://example.com/package","licenseID":"terms","managed":false
    }}]);
    state["platforms"][0]["components"] = components.clone();
    let client = client_with(state);
    let result = session(&client).await.call(GET, json!({"operation":"status"})).await;
    assert_eq!(result.output()["platforms"][0]["components"], components);
}

#[tokio::test]
async fn installing_the_instance_component_passes_its_own_license_and_skips_the_default_plan() {
    let client = client();
    let arguments =
        json!({"platform":"android","components":["app-instance"],"acceptLicenses":["terms"],"confirm":true});
    let result = session(&client).await.call(START, arguments).await;
    assert_eq!(result.output()["started"], true);
    assert_eq!(*client.reads.lock().unwrap(), 0);
    assert_eq!(
        client.starts.entries(),
        [TrailPlatformSetupStart {
            components: vec!["app-instance".into()],
            accepted_licenses: vec!["terms".into()],
            ..request(DevicePlatform::Android, true)
        }]
    );
}

#[tokio::test]
async fn only_the_confirmed_removal_tool_removes_a_component() {
    let client = client();
    let mut session = session(&client).await;
    let mut arguments = json!({"platform":"android","component":"app-instance"});
    assert!(session.call(REMOVE, arguments.clone()).await.is_error());
    assert!(client.removals.entries().is_empty());
    arguments["confirm"] = json!(true);
    let result = session.call(REMOVE, arguments).await;
    assert_eq!(result.output()["operation"], "remove");
    assert_eq!(result.output()["job"]["steps"], json!(["remove"]));
    assert_eq!(client.removals.entries(), [(DevicePlatform::Android, "app-instance".to_owned(), true)]);
    assert!(client.starts.entries().is_empty());
}

#[test]
fn components_outside_the_enum_are_rejected_by_the_schema() {
    let input = tool(START).input_schema.to_string();
    assert_eq!(
        tool(START).input_schema["properties"]["components"]["items"]["enum"],
        json!(["platform-tools", "app-instance"])
    );
    assert!(input.len() < 5 * 1024);
}

#[tokio::test]
async fn a_running_job_is_joined_without_asking_again() {
    let client = client_with(snapshot(true, json!([])));
    let result = session(&client).await.call(START, json!({ "platform": "ios" })).await;
    assert_eq!(result.output()["started"], true);
    assert_eq!(client.starts.entries().len(), 1);
}

#[tokio::test]
async fn a_pending_license_stops_start_and_the_license_text_is_readable() {
    let client = client_with(snapshot(false, json!([{ "id": "lic", "accepted": false }])));
    let mut session = session(&client).await;
    let refused = session.call(START, json!({ "platform": "ios", "confirm": true })).await;
    assert_eq!(refused.output()["licenseRequired"], true);
    assert_eq!(client.starts.entries(), []);
    let read = session.call(GET, json!({ "operation": "license", "platform": "ios", "id": "lic" })).await;
    assert_eq!(read.output()["license"]["text"], "text");
}

#[tokio::test]
async fn cancel_needs_a_platform() {
    let client = client();
    let mut session = session(&client).await;
    session.call(CANCEL, json!({ "platform": "ios" })).await.output();
    session.call(CANCEL, json!({ "platform": "ios", "component": "app-instance" })).await.output();
    let ios = api::DevicePlatform::Ios;
    assert_eq!(client.cancels.entries(), [(ios, None), (ios, Some("app-instance".to_owned()))]);
    session.call(CANCEL, json!({})).await.refusal();
}

#[tokio::test]
async fn bad_arguments_are_refused_before_the_client_is_touched() {
    let client = client();
    let mut session = session(&client).await;
    session.call(START, json!({})).await.refusal();
    session.call(GET, json!({ "operation": "status", "build": "x" })).await.refusal();
    session.call(GET, json!({ "operation": "status", "extra": true })).await.refusal();
    assert!(session.call(GET, json!({ "operation": "explode" })).await.is_error());
    assert!(session.call(GET, json!({ "operation": "status", "platform": "windows" })).await.is_error());
    assert_eq!(*client.reads.lock().unwrap(), 0);
    assert_eq!(client.starts.entries(), []);
}
