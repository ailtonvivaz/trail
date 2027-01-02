//! The device itself: its Session, screen, input and applications.

use serde_json::{Value, json};
use trail_base::{TrailError, TrailErrorCode};
use trail_daemon_operations::{OperationBody, OperationFailure};
use trail_session::testing::{FakeInputFixture, FakeSessionStage};

use crate::support::{ACTION, APPLICATION, CORRELATION, DEVICE, Daemon, client, observation, png};

fn policy(mode: &str) -> Value {
    json!({
        "mode": mode,
        "timeoutMilliseconds": 500,
        "pollIntervalMilliseconds": 10,
        "quietWindowMilliseconds": 20,
    })
}

fn tap(completion: Value) -> Value {
    client(json!({
        "actionId": ACTION,
        "action": { "scope": "physical", "kind": "tap", "point": { "x": 0.25, "y": 0.75 } },
        "completion": completion,
    }))
}

#[tokio::test]
async fn health_and_the_device_list_answer_the_contract() {
    let daemon = Daemon::new();
    let health = daemon.json("getHealth", &Value::Null).await;
    assert_eq!(health["daemonBootId"], "daemon-operations");
    assert_eq!(
        health["metadata"],
        json!({ "correlationId": CORRELATION, "protocolVersion": { "major": 0, "minor": 12 } })
    );

    let list = daemon.json("listDevices", &Value::Null).await;
    assert_eq!(list["devices"][0]["deviceId"], DEVICE);
    assert_eq!(list["devices"][0]["name"], "iPhone");
    assert_eq!(list["devices"].as_array().unwrap().len(), 1);
    assert_eq!(list["metadata"]["correlationId"], CORRELATION);

    daemon.application.begin_shutdown().await;
    let refused = daemon.refusal("getHealth", &Value::Null).await;
    assert_eq!(refused.code, TrailErrorCode::DaemonUnavailable);
    assert_eq!(refused.message, "The daemon is draining or stopped.");
    assert!(refused.retryable);
}

#[tokio::test]
async fn full_page_on_a_static_screen_returns_the_original_png_with_one_page() {
    let daemon = Daemon::new();
    let request = client(json!({"applicationId":APPLICATION}));
    let reply = daemon.serve("captureFullPageScreenshot", &request).await.unwrap();
    assert_eq!(reply.body, OperationBody::Bytes { content_type: "image/png".to_owned(), data: png() });
    assert!(reply.headers.contains(&("X-Trail-Viewport-Height", "400".to_owned())));
    assert!(!reply.headers.iter().any(|(key, _)| key.starts_with("X-Trail-Fixed-")));
    let scroll_headers: Vec<_> = reply
        .headers
        .into_iter()
        .filter(|(key, _)| matches!(*key, "X-Trail-Page-Count" | "X-Trail-Page-Stop" | "X-Trail-Position-Restored"))
        .collect();
    assert_eq!(scroll_headers, vec![("X-Trail-Page-Count", "1".to_owned()), ("X-Trail-Page-Stop", "end".to_owned()),]);
}

#[tokio::test]
async fn full_page_missing_named_container_fails_before_any_swipe() {
    let daemon = Daemon::new();
    let request = client(json!({"applicationId":APPLICATION,"within":{"accessibilityIdentifier":"missing"}}));
    let error = daemon.refusal("captureFullPageScreenshot", &request).await;
    assert_eq!(error.code, TrailErrorCode::ScrollContainerNotFound);
}

#[tokio::test]
async fn the_screen_its_image_and_what_is_on_it_share_one_session() {
    let daemon = Daemon::new();
    let info = daemon.json("getScreenInfo", &client(json!({}))).await;
    assert_eq!(info["geometry"]["viewportInScreenPoints"], json!({ "x": 10, "y": 20, "width": 100, "height": 200 }));
    assert_eq!(info["geometry"]["pixelSize"], json!({ "width": 200, "height": 400 }));
    assert_eq!(info["geometry"]["orientation"], "portrait");
    assert_eq!(info["geometry"]["devicePhysicalOrientation"], "portrait");
    assert_eq!(info["metadata"]["correlationId"], CORRELATION);

    let image = daemon.serve("captureScreenImage", &client(json!({}))).await.unwrap();
    assert_eq!(image.status, 200);
    assert_eq!(image.body, OperationBody::Bytes { content_type: "image/png".to_owned(), data: png() });
    let header = |name: &str| {
        let found = image.headers.iter().find(|(header, _)| header.eq_ignore_ascii_case(name));
        found.map(|(_, value)| value.as_str())
    };
    assert_eq!(header("X-Trail-Correlation-ID"), Some(CORRELATION));
    assert_eq!(header("X-Trail-Device-ID"), Some("ios-simulator%3Adaemon-operations-device"));
    assert_eq!(header("X-Trail-Session-ID"), info["sessionId"].as_str());
    assert_eq!(header("X-Trail-Session-Generation"), Some("1"));
    assert_eq!(header("X-Trail-Viewport-Width"), Some("100.0"));
    assert_eq!(header("X-Trail-Pixel-Height"), Some("400"));
    assert_eq!(header("X-Trail-Screen-Scale"), Some("2.0"));
    assert_eq!(header("X-Trail-Screen-Orientation"), Some("portrait"));
    assert_eq!(header("X-Trail-Content-SHA256"), Some("a".repeat(64).as_str()));

    let snapshot = daemon.json("capturePerceptionSnapshot", &client(json!({ "applicationId": APPLICATION }))).await;
    assert_eq!(snapshot["applicationId"], APPLICATION);
    assert_eq!(snapshot["sessionId"], info["sessionId"]);
    assert_eq!(snapshot["generation"], info["generation"]);
    assert_eq!(snapshot["quality"], "complete");
    assert_eq!(snapshot["truncated"], false);
    let elements = snapshot["elements"].as_array().unwrap();
    let ids: Vec<_> = elements.iter().map(|element| element["elementId"].as_str().unwrap()).collect();
    assert_eq!(ids, ["node-0", "node-1"]);
    assert_eq!(elements[1]["parentElementId"], "node-0");
    assert_eq!(elements[1]["role"], "button");

    daemon.assert_idle();
    assert_eq!(daemon.count(FakeSessionStage::Screen), 1);
    assert_eq!(daemon.count(FakeSessionStage::Screenshot), 1);
    assert_eq!(daemon.count(FakeSessionStage::Perception), 1);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn system_sheet_snapshot_explains_the_external_button_without_publishing_a_target() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/86
    let daemon = Daemon::new();
    let mut screen = observation("Continue");
    screen.nodes.truncate(1);
    screen.external_control = true;
    daemon.adapter.set_perception_sequence(vec![screen], APPLICATION);
    let request = client(json!({ "applicationId": APPLICATION, "projection": "agent" }));
    let snapshot = daemon.json("capturePerceptionSnapshot", &request).await;
    assert_eq!(
        snapshot["externalControlHint"],
        "Trail detected a button from another process in the app area. This snapshot cannot show it. \
         Use take_screenshot or trail screen image screen.png, then tap by point."
    );
    assert_eq!(snapshot["elements"], json!([]));
    assert_eq!(snapshot["quality"], "complete");
    assert_eq!(snapshot["truncated"], false);
    assert!(snapshot.get("truncationReason").is_none());
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn an_application_in_the_background_is_refused_and_the_session_stays() {
    let daemon = Daemon::new();
    let refused = daemon
        .refusal("capturePerceptionSnapshot", &client(json!({ "applicationId": "com.example.background" })))
        .await;
    assert_eq!(refused.code, TrailErrorCode::ApplicationNotForeground);
    daemon.assert_idle();
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_tap_is_one_mutation_and_answers_its_whole_receipt() {
    let daemon = Daemon::new();
    let reply = daemon.json("performInputAction", &tap(policy("dispatch"))).await;
    let receipt = &reply["receipt"];
    assert_eq!(receipt["actionId"], ACTION);
    assert_eq!(receipt["deviceId"], DEVICE);
    assert_eq!(receipt["kind"], "tap");
    assert_eq!(receipt["scope"], "physical");
    assert_eq!(receipt["outcome"], "performed");
    assert_eq!(receipt["action"]["point"], json!({ "x": 0.25, "y": 0.75 }));
    assert_eq!(receipt["resolution"]["method"], "explicitPoint");
    assert_eq!(receipt["resolution"]["point"], json!({ "x": 0.25, "y": 0.75 }));
    assert_eq!(receipt["sequence"], 1);
    assert_eq!(reply["metadata"]["correlationId"], CORRELATION);
    daemon.assert_idle();
    assert_eq!(daemon.count(FakeSessionStage::Input), 1);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_scroll_answers_where_it_ended_or_why_it_could_not() {
    let daemon = Daemon::new();
    // The element is on the screen already: nothing to swipe.
    let until = json!({ "query": { "accessibilityIdentifier": "continue" }, "until": "appears" });
    let request = client(json!({ "applicationId": APPLICATION, "until": until, "perceptionProjection": "agent" }));
    let reply = daemon.json("scrollUntil", &request).await;
    assert_eq!((&reply["deviceId"], &reply["applicationId"]), (&json!(DEVICE), &json!(APPLICATION)));
    assert_eq!(reply["scroll"], json!({ "swipes": 0, "direction": "auto", "reachedEnd": false }));
    assert_eq!((&reply["element"]["until"], &reply["element"]["satisfied"]), (&json!("appears"), &json!(true)));
    assert_eq!(reply["terminalSnapshot"]["applicationId"], APPLICATION);
    assert_eq!(reply["metadata"]["correlationId"], CORRELATION);

    let page = client(json!({ "applicationId": APPLICATION, "direction": "down" }));
    let refused = daemon.refusal("scrollUntil", &page).await;
    assert_eq!(refused.code, TrailErrorCode::ScrollContainerNotFound);
    assert_eq!(
        refused.message,
        "Nothing on screen scrolls; Trail does not swipe blind. Name the container with `within`."
    );
    assert_eq!((refused.detail_value("swipes"), refused.detail_value("direction")), (Some("0"), Some("down")));
    assert_eq!(daemon.count(FakeSessionStage::Input), 0);
    daemon.assert_idle();
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_target_that_is_not_there_keeps_its_error_and_the_session() {
    let daemon = Daemon::with_input(FakeInputFixture::with_operation(|_| {
        Err(TrailError::new(TrailErrorCode::TargetNotFound, "No exact target matched.").detail("actionId", ACTION))
    }));
    let refused = daemon.refusal("performInputAction", &tap(policy("dispatch"))).await;
    assert_eq!(refused.code, TrailErrorCode::TargetNotFound);
    assert_eq!(refused.detail_value("actionId"), Some(ACTION));
    daemon.assert_idle();
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn an_action_and_a_wait_say_what_changed_on_the_screen() {
    let daemon = Daemon::new();
    let (before, after) = (observation("Before"), observation("After"));
    daemon.adapter.set_perception_sequence(vec![before.clone(), after.clone()], APPLICATION);
    let mut completion = policy("change");
    completion["applicationId"] = json!(APPLICATION);
    let reply = daemon.json("performInputAction", &tap(completion.clone())).await;
    let settled = &reply["receipt"]["synchronization"];
    assert_eq!(settled["terminal"], "changed");
    assert_eq!(settled["signal"], "semantic");
    assert_eq!(settled["baseline"]["deviceId"], DEVICE);
    assert_ne!(settled["terminalSnapshot"]["semanticFingerprint"], settled["baseline"]["semanticFingerprint"]);

    daemon.adapter.set_perception_sequence(vec![after, before], APPLICATION);
    let wait = client(json!({ "applicationId": APPLICATION, "policy": completion }));
    let result = daemon.json("waitForSynchronization", &wait).await["result"].clone();
    assert_eq!(result["terminal"], "changed");
    assert_eq!(result["signal"], "semantic");
    assert_eq!(result["changed"], true);
    assert_eq!(result["observationCount"], 1);
    daemon.assert_idle();
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_client_names_a_device_as_a_person_does_and_never_as_the_daemon() {
    let daemon = Daemon::new();
    let mut named = client(json!({}));
    named["deviceId"] = json!("iPhone");
    assert_eq!(daemon.json("getScreenInfo", &named).await["deviceId"], DEVICE);

    let mut unknown = client(json!({}));
    unknown["deviceId"] = json!("Pixel 9");
    assert_eq!(daemon.refusal("getScreenInfo", &unknown).await.code, TrailErrorCode::DeviceNotFound);

    let mut daemon_kind = client(json!({}));
    daemon_kind["clientKind"] = json!("daemon");
    let refused = daemon.refusal("getScreenInfo", &daemon_kind).await;
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    assert_eq!(refused.detail_value("field"), Some("clientKind"));
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn push_optionals_are_omitted_and_null_is_allowed_inside_the_document() {
    let daemon = Daemon::new();
    for extra in [
        json!({"body":"Ready", "payload":null}),
        json!({"body":null, "payload":{"aps":{"alert":"Ready"}}}),
        json!({"data":null, "title":"Ready"}),
    ] {
        let mut input = client(extra);
        input["operation"] = json!("send_push");
        input["applicationId"] = json!(APPLICATION);
        let result = daemon.serve_bytes("performNotificationOperation", serde_json::to_vec(&input).unwrap()).await;
        assert_eq!(result, Err(OperationFailure::RequestMismatch));
    }
    let nested = client(json!({
        "operation":"send_push", "applicationId":APPLICATION, "deviceId":"Missing device",
        "payload":{"aps":{"alert":"Ready"},"order":[null]}
    }));
    assert_eq!(daemon.refusal("performNotificationOperation", &nested).await.code, TrailErrorCode::DeviceNotFound);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_body_that_is_not_the_operations_input_is_a_mismatch() {
    let daemon = Daemon::new();
    for body in [&b""[..], b"{", b"[]", br#"{"deviceId":"iPhone"}"#, br#"{"deviceId":1,"clientKind":"test"}"#] {
        let refused = daemon.serve_bytes("getScreenInfo", body.to_vec()).await;
        assert_eq!(refused, Err(OperationFailure::RequestMismatch), "{}", String::from_utf8_lossy(body));
    }
    assert!(daemon.table.operation_ids().all(|operation| !matches!(operation, "shutdownDaemon" | "retireDaemon")));
}

#[tokio::test]
async fn a_device_is_turned_off_and_on_by_name() {
    let daemon = Daemon::new();
    let device = json!({ "deviceId": "iPhone" });
    let stopped = daemon.json("stopDevice", &device).await;
    assert_eq!(stopped["alreadyStopped"], false);
    assert_eq!(stopped["device"]["deviceId"], DEVICE);
    assert_eq!(daemon.json("stopDevice", &device).await["alreadyStopped"], true);
    let not_ready = daemon.refusal("getScreenInfo", &client(json!({}))).await;
    assert_eq!(not_ready.code, TrailErrorCode::DeviceNotReady);
    assert_eq!(daemon.json("startDevice", &device).await["alreadyStarted"], false);
    assert_eq!(daemon.json("getScreenInfo", &client(json!({}))).await["deviceId"], DEVICE);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn deep_links_are_saved_listed_and_deleted() {
    let daemon = Daemon::new();
    let link = json!({ "applicationId": APPLICATION, "name": "Home", "url": "exampleapp://home" });
    let saved = daemon.json("saveDeepLink", &link).await;
    let listed = daemon.json("listSavedDeepLinks", &json!({ "applicationId": APPLICATION })).await;
    assert_eq!(listed["links"], saved["links"]);
    assert_eq!(listed["links"][0]["url"], "exampleapp://home");

    let relative = json!({ "applicationId": APPLICATION, "name": "Home", "url": "/home" });
    let refused = daemon.refusal("saveDeepLink", &relative).await;
    assert_eq!(refused.message, "A saved Deep Link requires an absolute URL.");
    assert_eq!(refused.detail_value("field"), Some("url"));

    let gone = json!({ "applicationId": APPLICATION, "linkId": listed["links"][0]["id"] });
    assert_eq!(daemon.json("deleteSavedDeepLink", &gone).await["deleted"], true);
    assert_eq!(daemon.json("deleteSavedDeepLink", &gone).await["deleted"], false);
}

#[tokio::test]
async fn the_daemons_own_settings_change_one_field_at_a_time_and_say_what_is_kept() {
    let daemon = Daemon::new();
    let quit = daemon.json("getQuitSettings", &json!({})).await;
    assert_eq!((&quit["keepInMenuBar"], &quit["devicesOnQuit"]), (&json!(true), &json!("ask")));
    let quit = daemon.json("changeQuitSettings", &json!({ "devicesOnQuit": "keepRunning" })).await;
    assert_eq!((&quit["keepInMenuBar"], &quit["devicesOnQuit"]), (&json!(true), &json!("keepRunning")));
    assert_eq!(daemon.json("getQuitSettings", &json!({})).await["devicesOnQuit"], "keepRunning");
    let refused = daemon.refusal("changeQuitSettings", &json!({})).await;
    assert_eq!(refused.message, "A quit settings change needs keepInMenuBar or devicesOnQuit.");
    // An array is not a body with every field left out.
    assert_eq!(daemon.serve_bytes("changeQuitSettings", b"[]".to_vec()).await, Err(OperationFailure::RequestMismatch));

    let capture = daemon.json("changeCaptureSettings", &json!({ "soundReminderSuppressed": true })).await;
    assert_eq!((&capture["recordsDeviceSound"], &capture["soundReminderSuppressed"]), (&json!(false), &json!(true)));
    assert_eq!(capture["systemAudioPermission"], "notDetermined");
    assert_eq!(daemon.json("getCaptureSettings", &json!({})).await["soundReminderSuppressed"], true);

    assert_eq!(daemon.json("getToolsets", &json!({})).await["enabled"], json!(["basic"]));
    let toolsets = daemon.json("setToolsets", &json!({ "enabled": ["network", "device"] })).await;
    assert_eq!(toolsets["enabled"], json!(["basic", "device", "network"]));
    let refused = daemon.refusal("setToolsets", &json!({ "enabled": ["unknown"] })).await;
    assert_eq!(refused.message, "Unknown toolset 'unknown'.");
    assert_eq!(daemon.json("getToolsets", &json!({})).await["enabled"], json!(["basic", "device", "network"]));
}

#[tokio::test]
async fn prepare_device_requires_confirmation_and_reopens_the_used_phone_before_replying() {
    let phone = "ios-device:00008150-001A2B3C4D5E6F70";
    let daemon = Daemon::with_iphone(phone);
    let request = json!({"deviceId": phone});
    daemon.json("useDevice", &request).await;
    let refused = daemon.refusal("prepareDevice", &request).await;
    assert_eq!(refused.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(daemon.count(FakeSessionStage::PrepareDevice), 0);
    assert_eq!(daemon.count(FakeSessionStage::Shutdown), 0);
    let mut changes = daemon.application.host_readiness_changes();
    let reply = daemon.json("prepareDevice", &json!({"deviceId": phone, "confirm": true})).await;
    assert_eq!(
        reply,
        json!({"deviceId": phone, "metadata": {
            "correlationId": CORRELATION, "protocolVersion": {"major": 0, "minor": 12}
        }})
    );
    let stages: Vec<_> = daemon
        .adapter
        .recorded_events()
        .into_iter()
        .map(|event| event.stage)
        .filter(|stage| {
            matches!(
                stage,
                FakeSessionStage::Create | FakeSessionStage::ShutdownComplete | FakeSessionStage::PrepareDevice
            )
        })
        .collect();
    assert_eq!(
        stages,
        [
            FakeSessionStage::Create,
            FakeSessionStage::ShutdownComplete,
            FakeSessionStage::PrepareDevice,
            FakeSessionStage::Create
        ]
    );
    assert_eq!(tokio::time::timeout(std::time::Duration::from_secs(2), changes.next()).await.unwrap(), Some(()));
    let list = daemon.json("listDevices", &Value::Null).await;
    assert_eq!(list["devices"][0]["usage"]["requested"], true);
    daemon.json("releaseDevice", &request).await;
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn prepare_device_is_directed_and_refuses_a_simulator() {
    let daemon = Daemon::new();
    let error = daemon.refusal("prepareDevice", &json!({"deviceId": DEVICE, "confirm": true})).await;
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(daemon.count(FakeSessionStage::PrepareDevice), 0);

    let phone = "ios-device:00008150-001A2B3C4D5E6F70";
    let daemon = Daemon::with_iphone(phone);
    daemon.json("prepareDevice", &json!({"deviceId": phone, "confirm": true})).await;
    assert_eq!(daemon.count(FakeSessionStage::Create), 1);
    let list = daemon.json("listDevices", &Value::Null).await;
    assert_eq!(list["devices"][0]["usage"]["requested"], false);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn prepare_device_releases_the_claim_and_updates_readiness_even_on_failure() {
    use trail_session::testing::FakeStageFault;

    let phone = "ios-device:00008150-001A2B3C4D5E6F70";
    let daemon = Daemon::with_iphone(phone);
    let request = json!({"deviceId": phone, "confirm": true});
    let mut changes = daemon.application.host_readiness_changes();
    daemon.adapter.set_fault(
        Some(FakeStageFault::once(
            TrailError::new(TrailErrorCode::DeviceNotReady, "Could not mount the image.")
                .detail("reason", "ddi_mount_failed"),
        )),
        FakeSessionStage::PrepareDevice,
    );
    let error = daemon.refusal("prepareDevice", &request).await;
    assert_eq!(error.detail_value("reason"), Some("ddi_mount_failed"));
    assert_eq!(daemon.count(FakeSessionStage::Create), 0);
    assert_eq!(tokio::time::timeout(std::time::Duration::from_secs(2), changes.next()).await.unwrap(), Some(()));
    daemon.json("prepareDevice", &request).await;
    assert_eq!(daemon.count(FakeSessionStage::PrepareDevice), 2);
    assert_eq!(daemon.count(FakeSessionStage::Create), 1);
    daemon.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_phone_preparation_keeps_the_daemon_after_its_request_is_gone() {
    let phone = "ios-device:00008150-001A2B3C4D5E6F70";
    let daemon = std::sync::Arc::new(Daemon::with_iphone(phone));
    let preparing = daemon.adapter.barrier(FakeSessionStage::PrepareDevice);
    preparing.close();
    let asking = daemon.clone();
    let request = tokio::spawn(async move {
        asking.json("prepareDevice", &json!({"deviceId": phone, "confirm": true})).await;
    });
    preparing.wait_for_arrivals(1).await;
    request.abort();
    assert!(request.await.unwrap_err().is_cancelled());
    let error = daemon.application.retire_if_idle().map(|_| ()).unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("daemon_busy"));

    preparing.open();
    let retired = async {
        while daemon.application.retire_if_idle().is_err() {
            tokio::task::yield_now().await;
        }
    };
    tokio::time::timeout(std::time::Duration::from_secs(2), retired).await.unwrap();
    daemon.application.begin_shutdown().await;
    assert_eq!(daemon.count(FakeSessionStage::Create), 1);
}

#[tokio::test]
async fn instance_discard_rejects_an_incomplete_reservation_or_a_remote_caller_before_lookup() {
    let daemon = Daemon::new();
    let id = format!("ios-instance:{}", "a".repeat(32));
    for body in [json!({"deviceId": id, "clientKind": "mcp"}), json!({"deviceId": id, "clientInstanceId": "agent"})] {
        let error = daemon.refusal("discardInstance", &body).await;
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        assert!(error.message.contains("together"));
    }
    let request = json!({"deviceId": id, "clientKind": "mcp", "clientInstanceId": "agent"});
    match daemon.serve_remote("discardInstance", &request).await {
        Err(OperationFailure::Trail(error)) => assert_eq!(error.code, TrailErrorCode::Forbidden),
        other => panic!("a remote reservation must never authorize a discard: {other:?}"),
    }
}

#[tokio::test]
async fn a_remote_caller_cannot_address_an_instance_even_for_cached_assets_or_a_run() {
    let daemon = Daemon::new();
    for namespace in ["ios-instance", "android-instance"] {
        let id = format!("{namespace}:{}", "a".repeat(32));
        let screen = client(json!({"deviceId": id, "clientKind": "remote"}));
        let mut frame = screen.clone();
        frame["revision"] = json!("a".repeat(64));
        frame["sha256"] = json!("b".repeat(64));
        let mut model = screen.clone();
        model["sha256"] = json!("c".repeat(64));
        model["offset"] = json!(0);
        model["length"] = json!(16);
        for (operation, body) in [
            ("getScreenInfo", screen.clone()),
            ("resolveDeviceFrame", screen),
            ("readDeviceFrameAsset", frame),
            ("readDeviceModelAsset", model),
            ("cancelScenarioRun", json!({"deviceId": id})),
        ] {
            match daemon.serve_remote(operation, &body).await {
                Err(OperationFailure::Trail(error)) => {
                    assert_eq!(error.code, TrailErrorCode::Forbidden, "{operation}");
                    assert_eq!(error.message, "App instances are local to this host.", "{operation}");
                }
                other => panic!("{operation} should refuse the instance before lookup: {other:?}"),
            }
        }
    }
}
