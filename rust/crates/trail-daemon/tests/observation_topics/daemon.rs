//! The topics about the daemon itself, its devices, Sessions and settings.

use std::collections::BTreeMap;
use std::time::Duration;

use serde_json::{Value, json};
use trail_base::TrailErrorCode;
use trail_daemon::infrastructure::{RemoteRequestSecurityPolicy, WebMirrorRequestSecurityPolicy};
use trail_daemon::observations::ObservationKey;
use trail_remote::testing::{TestDeviceKey, enter_code};
use trail_remote::{RemotePairingSecretKind, TrailRemotePairingKey};

use crate::observation_topics::support::{Daemon, owner};

// MARK: Devices and Sessions

#[tokio::test]
async fn devices_sends_the_catalog_and_again_when_a_client_starts_or_stops_using_one() {
    let daemon = Daemon::new();
    let mut devices = daemon.subscribe(daemon.global("devices")).await.unwrap();
    let first = devices.next().await;
    assert_eq!(first["devices"][0]["deviceId"], daemon.device_id.as_str());
    assert_eq!(first["metadata"]["correlationId"], "observation");

    let hold = daemon.application.open_session_hold("connection", &daemon.device_id, &owner()).await.unwrap();
    let client = |value: &Value| value["devices"][0]["usage"]["clients"][0].clone();
    let held = devices.next_where(|value| client(value)["active"] == true).await;
    assert_eq!(client(&held)["kind"], "cli");
    assert_eq!(client(&held)["instanceId"], "topic-client");

    hold.close(trail_daemon_services::SessionHoldReleaseReason::ClientRequest).await;
    // The client that left stays listed for its grace, no longer active.
    let released = devices.next_where(|value| client(value)["active"] == false).await;
    assert_eq!(client(&released)["instanceId"], "topic-client");
}

#[tokio::test]
async fn sessions_sends_none_and_then_the_one_a_client_opened() {
    let daemon = Daemon::new();
    let mut sessions = daemon.subscribe(daemon.global("sessions")).await.unwrap();
    assert_eq!(sessions.next().await, json!({ "snapshots": [] }));

    let _hold = daemon.application.open_session_hold("connection", &daemon.device_id, &owner()).await.unwrap();
    let ready = sessions.next_where(|value| value["snapshots"][0]["state"] == "ready").await;
    assert_eq!(ready["snapshots"][0]["deviceId"], daemon.device_id.as_str());
}

#[tokio::test]
async fn device_drivers_sends_who_uses_the_device_and_takes_no_parameters() {
    let daemon = Daemon::new();
    let mut drivers = daemon.subscribe(daemon.of_device("deviceDrivers")).await.unwrap();
    assert_eq!(drivers.next().await["drivers"], json!([]));
    let _hold = daemon.application.open_session_hold("connection", &daemon.device_id, &owner()).await.unwrap();
    let used = drivers.next_where(|value| value["drivers"].as_array().is_some_and(|all| !all.is_empty())).await;
    assert_eq!(used["deviceId"], daemon.device_id.as_str());

    assert_eq!(
        daemon.refusal(daemon.global("deviceDrivers")).await,
        (
            TrailErrorCode::InvalidArgument,
            "The deviceDrivers topic needs a device.".to_owned(),
            Some("deviceId".to_owned())
        )
    );
    let mut key = daemon.of_device("deviceDrivers");
    key.parameters.insert("limit".to_owned(), "1".to_owned());
    assert_eq!(
        daemon.refusal(key).await,
        (
            TrailErrorCode::InvalidArgument,
            "The deviceDrivers topic does not take parameters.".to_owned(),
            Some("params.limit".to_owned())
        )
    );
}

// MARK: Settings

#[tokio::test]
async fn remote_access_is_local_only_and_cannot_request_approver_privileges() {
    let (daemon, _service) = Daemon::with_remote_access();
    for topics in
        [RemoteRequestSecurityPolicy::PAIRED_OBSERVATION_TOPICS, WebMirrorRequestSecurityPolicy::OBSERVATION_TOPICS]
    {
        let allowed = topics.iter().map(|name| (*name).to_owned()).collect();
        assert!(daemon.registry.restricted(&allowed).descriptor("remoteAccess").is_none());
    }
    let key = daemon.global_with("remoteAccess", &[("approver", "true")]);
    assert_eq!(
        daemon.refusal(key).await,
        (
            TrailErrorCode::InvalidArgument,
            "The remoteAccess topic does not take parameters.".to_owned(),
            Some("params.approver".to_owned())
        )
    );
}

#[tokio::test]
async fn remote_access_pushes_nearby_progress_without_marking_shown_or_sending_codes() {
    let (daemon, service) = Daemon::with_remote_access();
    let mut subscription = daemon.subscribe(daemon.global("remoteAccess")).await.unwrap();
    let first = subscription.next().await;
    assert_eq!(first["enabled"], false);
    assert_eq!(first["nearbyPairing"]["approverPresent"], false);
    assert_eq!(first["pendingRequests"], json!([]));

    service.set_enabled(true).await.unwrap();
    assert_eq!(subscription.next().await["enabled"], true);
    service.note_approver(service.now()).await;
    let key = TestDeviceKey::generate();
    let ticket = service
        .submit_nearby_pairing("iPhone", "iPhone18,1", &key.signing_request("iPhone"), None, service.now())
        .await
        .unwrap();
    let id = &ticket.request.request_id;
    let pending = subscription.next_where(|value| value["pendingRequests"][0]["requestId"] == id.as_str()).await;
    assert_eq!(pending["pendingRequests"][0]["shown"], false);
    assert_eq!(pending["pendingRequests"][0]["confirmationCode"], "");
    assert_eq!(pending["pendingRequests"][0]["codeVerified"], false);

    let shown = service.mark_pairing_shown(id, service.now()).await.unwrap();
    assert_eq!(subscription.next().await["pendingRequests"][0]["shown"], true);
    let authority = TrailRemotePairingKey::bytes(&shown.fingerprint).unwrap().try_into().unwrap();
    let code = &shown.pending_requests[0].confirmation_code;
    enter_code(service.pairing(), id, &key, &authority, code, service.now()).unwrap();
    let verified = subscription.next().await;
    assert_eq!(verified["pendingRequests"][0]["codeVerified"], true);
    assert_eq!(verified["pendingRequests"][0]["confirmationCode"], "");
    assert_eq!(verified["clients"], json!([]));
    service.decide(id, false, None, service.now()).await.unwrap();
    assert_eq!(subscription.next().await["pendingRequests"], json!([]));
}

#[tokio::test]
async fn remote_access_hides_link_codes_and_open_qr_windows() {
    let (daemon, service) = Daemon::with_remote_access();
    service.set_enabled(true).await.unwrap();
    service.open_pairing_session(RemotePairingSecretKind::Qr, service.now()).await.unwrap();
    let link = service.open_pairing_session(RemotePairingSecretKind::Link, service.now()).await.unwrap();
    let key = TestDeviceKey::generate();
    service
        .submit_pairing(
            &link.session.session_id,
            &link.session.secret,
            "iPhone",
            "iPhone18,1",
            &key.signing_request("iPhone"),
            None,
            service.now(),
        )
        .await
        .unwrap();
    let mut subscription = daemon.subscribe(daemon.global("remoteAccess")).await.unwrap();
    let snapshot = subscription.next().await;
    assert!(snapshot.get("pairingSession").is_none());
    assert_eq!(snapshot["pendingRequests"][0]["kind"], "link");
    assert_eq!(snapshot["pendingRequests"][0]["confirmationCode"], "");
}

#[tokio::test]
async fn the_daemons_settings_are_sent_and_again_only_when_they_change() {
    let daemon = Daemon::new();
    let mut quit = daemon.subscribe(daemon.global("quitSettings")).await.unwrap();
    let mut captures = daemon.subscribe(daemon.global("captureSettings")).await.unwrap();
    let mut toolsets = daemon.subscribe(daemon.global("toolsets")).await.unwrap();
    let first = quit.next().await;
    let first_captures = captures.next().await;
    let first_toolsets = toolsets.next().await;
    assert_eq!(first["metadata"]["correlationId"], "observation");
    assert_eq!(first_captures["metadata"]["correlationId"], "observation");
    assert_eq!(first_toolsets["metadata"]["correlationId"], "observation");

    let settings = daemon.application.quit_settings();
    let kept = settings.settings().keep_in_menu_bar;
    settings.change(Some(kept), None).unwrap();
    quit.assert_quiet(Duration::from_millis(100)).await;
    settings.change(Some(!kept), None).unwrap();
    assert_eq!(first["keepInMenuBar"], json!(kept));
    assert_eq!(quit.next().await["keepInMenuBar"], json!(!kept));
    captures.assert_quiet(Duration::from_millis(50)).await;
    toolsets.assert_quiet(Duration::from_millis(50)).await;
}

#[tokio::test]
async fn physical_device_preferences_are_sent_and_again_when_one_changes() {
    let daemon = Daemon::new();
    let mut preferences = daemon.subscribe(daemon.global("physicalDevicePreferences")).await.unwrap();
    let first = preferences.next().await;
    let before = first["turnOnWirelessWhenPlugged"].as_bool().unwrap();
    daemon.application.physical_device_preferences().set(!before).await.unwrap();
    let changed = preferences.next_where(|value| value["turnOnWirelessWhenPlugged"] != json!(before)).await;
    assert_eq!(changed["turnOnWirelessWhenPlugged"], json!(!before));
}

#[tokio::test]
async fn deep_links_sends_one_applications_links_and_takes_exactly_that_application() {
    let daemon = Daemon::new();
    let key = |parameters: &[(&str, &str)]| {
        let parameters = parameters
            .iter()
            .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
            .collect::<BTreeMap<_, _>>();
        ObservationKey::new("deepLinks", None, parameters)
    };
    let refused = (
        TrailErrorCode::InvalidArgument,
        "The deepLinks topic takes exactly one parameter, applicationId.".to_owned(),
        Some("applicationId".to_owned()),
    );
    for wrong in [&[][..], &[("applicationId", "")], &[("applicationId", "com.example.app"), ("limit", "1")]] {
        assert_eq!(daemon.refusal(key(wrong)).await, refused);
    }

    let mut links = daemon.subscribe(key(&[("applicationId", "com.example.app")])).await.unwrap();
    assert_eq!(links.next().await["links"], json!([]));
    daemon.application.save_deep_link("com.example.app", Some("Home"), "exampleapp://home").unwrap();
    let saved = links.next().await;
    assert_eq!(saved["links"][0]["url"], "exampleapp://home");
}

// MARK: The host

#[tokio::test]
async fn a_host_without_the_android_tools_still_sends_a_first_value_of_each_topic() {
    let daemon = Daemon::new();
    for (topic, expected) in [
        ("adbLocalNetworkBlocked", json!(false)),
        ("adbServerRestartOffered", json!(false)),
        ("deviceArt", json!({ "profiles": [] })),
    ] {
        let mut subscription = daemon.subscribe(daemon.global(topic)).await.unwrap();
        assert_eq!(subscription.next().await, expected, "{topic}");
    }
    let mut pairings = daemon.subscribe(daemon.global("devicePairings")).await.unwrap();
    assert_eq!(pairings.next().await["pairings"], json!([]));
    let mut readiness = daemon.subscribe(daemon.global("hostReadiness")).await.unwrap();
    assert_eq!(readiness.next().await["metadata"]["correlationId"], "observation");
}
