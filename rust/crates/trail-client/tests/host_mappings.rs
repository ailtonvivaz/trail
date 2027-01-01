//! Protected screens, host readiness, exclusive control and the daemon-wide device settings as the
//! client reads them.

use crate::support;

use serde_json::{Value, json};
use support::{FakeDaemon, Raw, metadata};
use trail_api::ProtocolVersion;
use trail_client::{
    Surface, TrailClientError, TrailClientErrorCode as Code, TrailClientErrorGuidance, TrailObservationPayloadKey,
    TrailObservationTopic,
};
use trail_client_models::{
    ApplicationOperation, DeviceEnvironment, HostReadinessReport, HostReadinessStatus, PhysicalDevicePreferences,
    ProtectedScreen, ProtectedScreenCredential, ProtectedScreenKind, ProtectedScreenResult, ReadinessCheckStatus,
};

const CONTROLLED: &str = "ios-simulator:CTRL-1";
const APPLICATION: &str = "com.example.Sample";

#[test]
fn remote_access_topic_reads_verification_and_refuses_secrets() {
    let topic = TrailObservationTopic::remote_access();
    assert_eq!(topic.name, "remoteAccess");
    assert_eq!(topic.device_id, None);
    let mut message = json!({ "value": {
        "enabled": true, "addresses": [], "port": 7411, "daemonId": "example", "fingerprint": "example",
        "clients": [], "metadata": metadata(),
        "pendingRequests": [{
            "requestId": "req", "deviceName": "iPhone", "deviceModel": "iPhone18,1", "requestedAt": 15,
            "kind": "nearby", "shown": true, "codeVerified": true, "confirmationCode": ""
        }]
    }});
    let decode = |body: &Value| topic.decode(&body.to_string(), TrailObservationPayloadKey::Value);
    let status = decode(&message).unwrap();
    assert_eq!(status.pending_requests[0].code_verified, Some(true));
    message["value"]["pendingRequests"][0]["confirmationCode"] = json!("012345");
    assert_eq!(decode(&message).unwrap_err().code, Code::ProtocolMismatch);
    message["value"]["pendingRequests"] = json!([]);
    message["value"]["pairingSession"] = json!({ "sessionId": "pair", "expiresAt": 30, "pairingURL": "example" });
    assert_eq!(decode(&message).unwrap_err().code, Code::ProtocolMismatch);
}

#[tokio::test]
async fn reporting_pending_requests_marks_only_links_and_discards_nearby_codes() {
    let daemon = FakeDaemon::start(|_, _| {
        (
            200,
            json!({
                "enabled": true, "port": 7411, "addresses": ["192.0.2.20"],
                "daemonId": "d", "fingerprint": "a", "clients": [], "metadata": metadata(),
                "pendingRequests": [{
                    "requestId": "n", "deviceName": "Ada", "deviceModel": "iPhone", "kind": "nearby",
                    "confirmationCode": "012345", "requestedAt": "2026-01-02T03:04:05Z",
                    "shown": false, "codeVerified": false
                }, {
                    "requestId": "l", "deviceName": "Grace", "deviceModel": "iPad", "kind": "link",
                    "confirmationCode": "112233", "requestedAt": "2026-01-02T03:04:05Z", "shown": false
                }]
            }),
        )
    })
    .await;
    let (client, _) = daemon.client();
    let status = client.remote_access(false).await.unwrap();
    let reported = client.marking_pending_requests_shown(status).await;
    let nearby = &reported.pending_requests[0];
    assert_eq!(nearby.code_verified, Some(false));
    assert!(!nearby.shown);
    assert_eq!(nearby.confirmation_code, "");
    assert_eq!(reported.pending_requests[1].confirmation_code, "112233");
    assert!(reported.pending_requests[1].shown);
    assert_eq!(daemon.bodies("/v0/remote-pairing-shown-marks"), [json!({"requestId": "l"})]);
}

fn protected_screen(value: Value) -> Result<ProtectedScreen, trail_client_models::TrailClientError> {
    ProtectedScreen::try_from(serde_json::from_value::<trail_api::ProtectedScreen>(value).unwrap())
}

fn protected_result(value: Value) -> ProtectedScreenResult {
    let wire: trail_api::ProtectedScreenResponse = serde_json::from_value(value).unwrap();
    ProtectedScreenResult::try_from(wire).unwrap()
}

#[test]
fn each_protected_screen_kind_maps_with_its_own_fields() {
    let screen = |kind, credential, package: Option<&str>| ProtectedScreen {
        kind,
        credential,
        package_name: package.map(str::to_owned),
        keyboard_shown: false,
    };
    let pin = Some(ProtectedScreenCredential::Pin);
    let cases = [
        (json!({ "kind": "lockScreen", "credential": "pin" }), screen(ProtectedScreenKind::LockScreen, pin, None)),
        (json!({ "kind": "lockScreen" }), screen(ProtectedScreenKind::LockScreen, None, None)),
        (
            json!({ "kind": "biometricPrompt", "packageName": "com.app" }),
            screen(ProtectedScreenKind::BiometricPrompt, None, Some("com.app")),
        ),
        (
            json!({ "kind": "application", "packageName": "com.bank" }),
            screen(ProtectedScreenKind::Application, None, Some("com.bank")),
        ),
    ];
    for (wire, expected) in cases {
        assert_eq!(protected_screen(wire).unwrap(), expected);
    }
}

#[test]
fn a_credential_off_the_lock_screen_or_a_package_on_it_is_invalid_output() {
    let credential = json!({ "kind": "application", "credential": "pin", "packageName": "a" });
    assert!(protected_screen(credential).is_err());
    let package = json!({ "kind": "lockScreen", "packageName": "com.android.systemui" });
    assert!(protected_screen(package).is_err());
}

fn protected_response() -> Value {
    json!({
        "deviceId": "android-emulator:Pixel", "sessionId": "s", "generation": 1, "metadata": metadata(),
    })
}

#[test]
fn an_absent_protected_screen_decodes_as_nothing_protected() {
    let result = protected_result(protected_response());
    assert_eq!(result.protected_screen, None);
    assert_eq!(result.device_id, "android-emulator:Pixel");
    // A daemon that does not say is read as one whose captures hide them.
    assert!(!result.capture_shows_protected_screens);
}

#[test]
fn capture_shows_protected_screens_comes_through_with_the_screen_it_applies_to() {
    let mut response = protected_response();
    response["protectedScreen"] = json!({ "kind": "lockScreen", "credential": "pin", "keyboardShown": false });
    response["captureShowsProtectedScreens"] = json!(true);

    let result = protected_result(response);

    assert_eq!(
        result.protected_screen,
        Some(ProtectedScreen {
            kind: ProtectedScreenKind::LockScreen,
            credential: Some(ProtectedScreenCredential::Pin),
            package_name: None,
            keyboard_shown: false,
        })
    );
    assert!(result.capture_shows_protected_screens);
}

fn readiness(can_use: bool, probes: Value) -> Result<HostReadinessReport, trail_client_models::TrailClientError> {
    let wire: trail_api::HostReadinessResponse =
        serde_json::from_value(json!({ "canUseTrail": can_use, "probes": probes, "metadata": metadata() })).unwrap();
    HostReadinessReport::try_from(wire)
}

fn probe(adapter: &str, platform: &str, status: &str, count: i64) -> Value {
    json!({ "adapterId": adapter, "platform": platform, "status": status, "availableDeviceCount": count })
}

#[test]
fn readiness_maps_typed_provider_diagnostics_and_report_availability() {
    let mut android = probe("android-emulator", "android", "unavailable", 0);
    android["diagnostic"] = json!({
        "code": "android_host_tool_not_found",
        "message": "Android host tooling was not found.",
        "fields": [{ "key": "tool", "value": "adb" }],
    });

    let report = readiness(true, json!([probe("ios-simulator", "ios", "ready", 2), android])).unwrap();

    assert!(report.can_use_trail);
    let platforms: Vec<&str> = report.probes.iter().map(|probe| probe.platform.as_str()).collect();
    assert_eq!(platforms, ["ios", "android"]);
    let statuses: Vec<HostReadinessStatus> = report.probes.iter().map(|probe| probe.status).collect();
    assert_eq!(statuses, [HostReadinessStatus::Ready, HostReadinessStatus::Unavailable]);
    let diagnostic = report.probes[1].diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str());
    assert_eq!(diagnostic, Some("android_host_tool_not_found"));
    assert_eq!(
        serde_json::to_value(report.metadata.protocol_version).unwrap(),
        serde_json::to_value(ProtocolVersion::CURRENT).unwrap()
    );
}

#[test]
fn an_inconsistent_aggregate_availability_flag_is_refused() {
    assert!(readiness(false, json!([probe("ios-simulator", "ios", "ready", 1)])).is_err());
}

#[test]
fn the_physical_readiness_fields_map_and_a_probe_without_them_reads_as_virtual() {
    let down = json!({ "code": "adb_server_unavailable", "message": "The adb server is not running on port 5037." });
    let mut physical = probe("android-device", "android", "unavailable", 0);
    physical["diagnostic"] = down.clone();
    physical["toolchain"] = json!({ "selection": "android_sdk", "path": "/sdk/adb", "version": "37.0.1" });
    physical["environment"] = json!("physical");
    physical["hostChecks"] = json!([{ "code": "adb_server", "status": "blocked", "diagnostic": down }]);
    let mut emulator = probe("android-emulator", "android", "blocked", 0);
    emulator["diagnostic"] = json!({ "code": "host_platform_has_no_devices", "message": "None." });

    let report = readiness(false, json!([physical, emulator])).unwrap();

    let named = |adapter: &str| report.probes.iter().find(|probe| probe.adapter_id == adapter).unwrap();
    let (physical, emulator) = (named("android-device"), named("android-emulator"));
    assert_eq!(physical.environment, DeviceEnvironment::Physical);
    let codes: Vec<&str> = physical.host_checks.iter().map(|check| check.code.as_str()).collect();
    assert_eq!(codes, ["adb_server"]);
    assert_eq!(physical.host_checks.first().map(|check| check.status), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(physical.toolchain.as_ref().map(|toolchain| toolchain.selection.as_str()), Some("android_sdk"));
    assert_eq!(emulator.environment, DeviceEnvironment::Emulator);
    assert!(emulator.host_checks.is_empty());
    assert!(emulator.physical_devices.is_empty());
}

#[test]
fn a_check_that_did_not_pass_without_a_diagnostic_is_refused() {
    let mut physical = probe("android-device", "android", "unavailable", 0);
    physical["diagnostic"] = json!({ "code": "adb_server_unavailable", "message": "Down." });
    physical["hostChecks"] = json!([{ "code": "adb_server", "status": "blocked" }]);
    assert!(readiness(false, json!([physical])).is_err());
}

#[tokio::test]
async fn physical_device_preferences_read_and_change_round_trip_the_setting() {
    let stored = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let setting = stored.clone();
    let daemon = FakeDaemon::start(move |_, body| {
        use std::sync::atomic::Ordering;
        if let Some(wanted) = body.get("turnOnWirelessWhenPlugged").and_then(Value::as_bool) {
            setting.store(wanted, Ordering::SeqCst);
        }
        let now = setting.load(Ordering::SeqCst);
        (200, json!({ "turnOnWirelessWhenPlugged": now, "metadata": metadata() }))
    })
    .await;
    let (client, _) = daemon.client();

    let initial = client.physical_device_preferences().await.unwrap();
    assert!(!initial.turn_on_wireless_when_plugged);

    let wanted = PhysicalDevicePreferences { turn_on_wireless_when_plugged: true };
    let changed = client.set_physical_device_preferences(wanted).await.unwrap();
    assert!(changed.turn_on_wireless_when_plugged);
    assert_eq!(daemon.last_body(), json!({ "turnOnWirelessWhenPlugged": true }));
    assert!(client.physical_device_preferences().await.unwrap().turn_on_wireless_when_plugged);
}

fn controller(kind: &str, instance: &str, name: &str, active: bool, since: i64) -> Value {
    json!({
        "client": { "kind": kind, "instanceId": instance, "name": name },
        "active": active,
        "sinceMonotonicNanoseconds": since,
    })
}

#[test]
fn device_drivers_decode_the_optional_controller_alongside_the_drivers() {
    let holder = controller("mcp", "mcp-claude", "Claude Code", true, 42);
    let wire: trail_api::DeviceDriversResponse = serde_json::from_value(json!({
        "deviceId": CONTROLLED, "drivers": [holder.clone()], "controller": holder.clone(),
    }))
    .unwrap();

    let written = serde_json::to_value(&wire).unwrap();

    assert_eq!(written["deviceId"], CONTROLLED);
    assert_eq!(written["drivers"], json!([holder.clone()]));
    assert_eq!(written["controller"], holder);
}

#[tokio::test]
async fn control_state_and_release_receipt_keep_the_controller_and_metadata() {
    let daemon = FakeDaemon::start_raw(|path, _| {
        let holder = controller("cli", "cli-codex", "Codex", false, 100);
        let mut answer = json!({ "deviceId": CONTROLLED, "metadata": metadata() });
        if path.contains("release") {
            answer["released"] = json!(true);
            answer["previousController"] = holder;
        } else {
            answer["controller"] = holder;
        }
        Some(Raw::json(200, &answer))
    })
    .await;
    let (client, _) = daemon.client();

    let control = client.device_control(CONTROLLED).await.unwrap();
    let release = client.release_device_control(CONTROLLED).await.unwrap();

    let control = serde_json::to_value(control).unwrap();
    assert_eq!(control["deviceId"], CONTROLLED);
    assert_eq!(control["controller"]["client"], json!({ "kind": "cli", "instanceId": "cli-codex", "name": "Codex" }));
    assert_eq!(control["controller"]["active"], false);
    assert_eq!(control["metadata"]["correlationId"], metadata()["correlationId"]);
    let release = serde_json::to_value(release).unwrap();
    assert_eq!(release["deviceId"], CONTROLLED);
    assert_eq!(release["released"], true);
    assert_eq!(release["previousController"]["client"]["name"], "Codex");
}

#[test]
fn control_conflict_guidance_names_the_holder_and_suggests_the_release_on_each_surface() {
    let error = TrailClientError::new(Code::DeviceControlConflict, "Device is controlled by Claude Code.")
        .retryable(true)
        .detail("deviceId", CONTROLLED)
        .detail("holderName", "Claude Code")
        .detail("holderInstanceId", "mcp-claude");

    let cli = TrailClientErrorGuidance::text(&error, &Surface::CLI).unwrap();
    assert!(cli.contains("Claude Code"), "{cli}");
    assert!(cli.contains("trail devices control release"), "{cli}");

    let mcp = TrailClientErrorGuidance::text(&error, &Surface::MCP).unwrap();
    assert!(mcp.contains("Claude Code"), "{mcp}");
    assert!(mcp.contains("release_device_control"), "{mcp}");
}

#[tokio::test]
async fn a_device_selector_resolves_to_the_canonical_tool_and_application_identity() {
    let resolved = "ios-simulator:11111111-2222-3333-4444-555555555555";
    let daemon = FakeDaemon::start(move |path, _| {
        let mut answer = json!({
            "deviceId": resolved, "sessionId": "session-tools", "generation": 1, "metadata": metadata(),
        });
        if path.contains("application") {
            answer["operation"] = json!("uninstall");
            answer["applicationId"] = json!(APPLICATION);
            answer["sequence"] = json!(1);
        } else {
            answer["providerId"] = json!("ios-simulator-tools");
            answer["capabilities"] = json!([]);
        }
        (200, answer)
    })
    .await;
    let (client, _) = daemon.client();

    let report = client.tool_capabilities("@started").await.unwrap();
    let receipt = client.uninstall_application("@started", APPLICATION).await.unwrap();

    assert_eq!(report.device_id, resolved);
    assert_eq!(receipt.device_id, resolved);
    assert_eq!(receipt.operation, ApplicationOperation::Uninstall);
}

#[tokio::test]
async fn tool_metadata_must_name_the_protocol_the_response_header_selected() {
    let daemon = FakeDaemon::start(|_, _| {
        let answer = json!({
            "providerId": "ios-simulator-tools", "deviceId": "ios-simulator:device-1",
            "sessionId": "session-tools", "generation": 3, "capabilities": [],
            "metadata": { "protocolVersion": { "major": 0, "minor": 2 }, "correlationId": "corr-tools" },
        });
        (200, answer)
    })
    .await;
    let (client, _) = daemon.client();

    let error = client.tool_capabilities("ios-simulator:device-1").await.unwrap_err();

    assert_eq!(error.code, Code::ProtocolMismatch);
    assert_eq!(error.message, "The daemon response metadata selected an incompatible protocol version.");
}
