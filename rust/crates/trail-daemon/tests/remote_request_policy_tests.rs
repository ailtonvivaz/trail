//! What the remote listener admits, by operation, path and observation topic.
use std::collections::HashSet;
use std::time::SystemTime;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon::infrastructure::RemoteRequestSecurityPolicy;
use trail_daemon::observations::ObservationTopicRegistry;
use trail_remote::testing::TestDeviceKey;
use trail_remote::{DaemonRemoteRequestCaller, RemoteClientRecord, RemoteClientStore};

fn paired() -> DaemonRemoteRequestCaller {
    let client = RemoteClientRecord {
        client_id: "client-ada".to_owned(),
        device_name: "iPhone".to_owned(),
        device_model: "iPhone18,1".to_owned(),
        key_fingerprint: RemoteClientStore::key_fingerprint(&TestDeviceKey::generate().subject_public_key_info()),
        certificate_der: vec![1],
        paired_at: SystemTime::now(),
        last_seen_at: None,
    };
    DaemonRemoteRequestCaller { client: Some(client), source_address: Some("192.0.2.9".to_owned()) }
}

fn pairing() -> DaemonRemoteRequestCaller {
    DaemonRemoteRequestCaller { client: None, source_address: Some("192.0.2.9".to_owned()) }
}

fn operation(name: &str, caller: &DaemonRemoteRequestCaller) -> TrailResult<()> {
    RemoteRequestSecurityPolicy.validate(None, Some(name), "", Some(caller))
}

fn path(path: &str, caller: &DaemonRemoteRequestCaller) -> TrailResult<()> {
    RemoteRequestSecurityPolicy.validate(None, None, path, Some(caller))
}

fn code(result: TrailResult<()>) -> Option<TrailErrorCode> {
    result.err().map(|error: TrailError| error.code)
}

#[test]
fn app_instance_management_and_the_global_feed_are_local_only() {
    for (caller, refusal) in [(paired(), TrailErrorCode::Forbidden), (pairing(), TrailErrorCode::Unauthenticated)] {
        for name in ["openInstance", "listInstances", "discardInstance"] {
            assert_eq!(code(operation(name, &caller)), Some(refusal), "{name}");
        }
    }
    assert!(!RemoteRequestSecurityPolicy::PAIRED_OBSERVATION_TOPICS.contains(&"instances"));
}

#[test]
fn a_paired_client_runs_the_allowed_operations_and_streams() {
    let paired = paired();
    for name in RemoteRequestSecurityPolicy::PAIRED_OPERATIONS {
        operation(name, &paired).unwrap();
    }
    path("/v0/screen-streams", &paired).unwrap();
    path("/v0/observations?x=1", &paired).unwrap();
    // The per-topic routes are gone for everyone.
    assert_eq!(code(path("/v0/device-observations", &paired)), Some(TrailErrorCode::Forbidden));
}

#[tokio::test]
async fn paired_mirrors_observe_screen_reader_state_without_cursor_or_speech() {
    assert_eq!(
        RemoteRequestSecurityPolicy::PAIRED_OBSERVATION_TOPICS,
        [
            "devices",
            "fold",
            "rotationLock",
            "deviceArt",
            "deviceDrivers",
            "physicalDevicePreferences",
            "scenarioRun",
            "screenReader"
        ]
    );
    let home = tempfile::tempdir().unwrap();
    let composition =
        support::bare_composition("remote-topics", home.path(), trail_base::ContinuousRuntimeClock::shared()).await;
    let registry: &ObservationTopicRegistry = &composition.observation_channel.registry;
    let allowed: HashSet<String> =
        RemoteRequestSecurityPolicy::PAIRED_OBSERVATION_TOPICS.iter().map(|topic| (*topic).to_owned()).collect();
    let remote = registry.restricted(&allowed);

    let names: HashSet<String> = remote.all().iter().map(|topic| topic.name.clone()).collect();
    assert_eq!(names, allowed);
    for private in ["sessions", "perception", "screenReaderCursor", "screenReaderSpeech"] {
        assert!(remote.descriptor(private).is_none(), "{private}");
        assert!(registry.descriptor(private).is_some(), "{private}");
    }
}

#[test]
fn a_physical_device_is_used_and_rotation_locked_from_a_paired_client_and_forgotten_only_on_the_mac() {
    let (paired, pairing) = (paired(), pairing());
    for name in [
        "useDevice",
        "releaseDevice",
        "useDeviceOverWifi",
        "restartADBServer",
        "getDeviceRotationLock",
        "setDeviceRotationLock",
    ] {
        operation(name, &paired).unwrap();
        assert_eq!(code(operation(name, &pairing)), Some(TrailErrorCode::Unauthenticated), "{name}");
    }
    for name in ["forgetDevice", "deleteDevice", "prepareDevice"] {
        assert_eq!(code(operation(name, &paired)), Some(TrailErrorCode::Forbidden), "{name}");
    }
}

#[test]
fn a_paired_client_ends_a_scenario_and_starts_checks_and_reads_none() {
    let paired = paired();
    operation("cancelScenarioRun", &paired).unwrap();
    for name in ["startScenarioRun", "validateScenario", "readScenarioRun"] {
        assert_eq!(code(operation(name, &paired)), Some(TrailErrorCode::Forbidden), "{name}");
    }
}

#[test]
fn the_mirrors_screen_fold_and_model_reads_are_allowed_to_paired_clients_only() {
    let (paired, pairing) = (paired(), pairing());
    for name in ["getScreenInfo", "getDeviceFold", "changeDeviceFold", "resolveDeviceModel", "readDeviceModelAsset"] {
        assert!(RemoteRequestSecurityPolicy::PAIRED_OPERATIONS.contains(&name), "{name}");
        operation(name, &paired).unwrap();
        // Never without a paired certificate.
        assert_eq!(code(operation(name, &pairing)), Some(TrailErrorCode::Unauthenticated), "{name}");
    }
    // Neighbouring reads stay closed: screenshots, perception, clipboard.
    for name in ["captureScreenImage", "captureFullPageScreenshot", "capturePerceptionSnapshot", "readClipboard"] {
        assert_eq!(code(operation(name, &paired)), Some(TrailErrorCode::Forbidden), "{name}");
    }
}

#[test]
fn anything_outside_the_allowlist_is_forbidden_even_to_a_paired_client() {
    let paired = paired();
    for name in [
        "getRemoteAccess",
        "changeRemoteAccess",
        "decideRemotePairing",
        "shutdownDaemon",
        "retireDaemon",
        "tap",
        "performNotificationOperation",
        "startPlatformSetup",
        "removePlatformComponent",
    ] {
        assert_eq!(code(operation(name, &paired)), Some(TrailErrorCode::Forbidden), "{name}");
    }
    assert_eq!(code(path("/v0/session-holds", &paired)), Some(TrailErrorCode::Forbidden));
}

#[test]
fn without_a_paired_certificate_only_pairing_is_open() {
    let pairing = pairing();
    operation("submitRemotePairing", &pairing).unwrap();
    operation("readRemotePairing", &pairing).unwrap();
    operation("updateNearbyPairing", &pairing).unwrap();
    assert_eq!(code(operation("decideRemotePairing", &pairing)), Some(TrailErrorCode::Unauthenticated));
    assert_eq!(code(operation("listDevices", &pairing)), Some(TrailErrorCode::Unauthenticated));
    assert_eq!(code(path("/v0/screen-streams", &pairing)), Some(TrailErrorCode::Unauthenticated));
}

#[test]
fn a_paired_device_renews_its_certificate_and_nobody_else_does() {
    operation("renewRemoteClientCertificate", &paired()).unwrap();
    assert!(operation("renewRemoteClientCertificate", &pairing()).is_err());
}

#[test]
fn a_browser_origin_is_refused_on_every_route() {
    let policy = RemoteRequestSecurityPolicy;
    let listed = policy.validate(Some("https://example.com"), Some("listDevices"), "", Some(&paired()));
    assert_eq!(code(listed), Some(TrailErrorCode::Forbidden));
    let submitted = policy.validate(Some("null"), Some("submitRemotePairing"), "", Some(&pairing()));
    assert_eq!(code(submitted), Some(TrailErrorCode::Forbidden));
}

#[test]
fn a_request_the_remote_listener_did_not_resolve_is_refused() {
    let resolved = RemoteRequestSecurityPolicy.validate(None, Some("listDevices"), "", None);
    assert_eq!(code(resolved), Some(TrailErrorCode::Forbidden));
}

use crate::support;
