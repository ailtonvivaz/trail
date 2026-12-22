use std::path::PathBuf;

use futures_util::FutureExt as _;
use serde_json::{Value, json};

use super::*;
use crate::hooks_operations::NetworkActivationRequest;
use crate::test_support::StatefulExecutor;

const DEVICE: &str = "IOS-HOOKS-CAMERA-TEST";

struct Fixture {
    root: tempfile::TempDir,
    configuration: IosSimulatorConfiguration,
    paths: IosSimulatorHooksPaths,
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let mut configuration = IosSimulatorConfiguration::new(root.path());
        configuration.xcrun_path = "/usr/bin/xcrun-hooks-camera-test".into();
        let paths = IosSimulatorHooksPaths::new(&configuration, DEVICE);
        std::fs::create_dir_all(&paths.directory).unwrap();
        Self { root, configuration, paths }
    }

    fn dylib(&self) -> PathBuf {
        self.root.path().join("TrailHooks.dylib")
    }

    fn frame(&self) -> String {
        self.root.path().join("camera-frame.bgra").to_string_lossy().into_owned()
    }

    fn coordinator(&self, executor: &Arc<StatefulExecutor>) -> IosSimulatorHooksCoordinator {
        let dylib = self.dylib();
        let live = executor.clone();
        IosSimulatorHooksCoordinator::new(self.configuration.clone(), executor.clone())
            .timeout(Duration::from_nanos(123_456_789))
            .dylib_resolver(Arc::new(move || {
                let dylib = dylib.clone();
                async move { Ok(Some(dylib)) }.boxed()
            }))
            .process_liveness(Arc::new(move |process_id: i64, _: &str| live.is_live(process_id)))
    }

    fn write_handshake(&self, application_id: &str, process_id: i64, owner: &HookOwnerIdentity) {
        let handshake = json!({
            "bundleId": application_id,
            "pid": process_id,
            "sessionId": owner.session_id,
            "generation": owner.generation,
        });
        std::fs::write(&self.paths.camera_handshake, handshake.to_string()).unwrap();
    }

    fn camera_config(&self) -> Value {
        serde_json::from_slice(&std::fs::read(&self.paths.camera_config).unwrap()).unwrap()
    }
}

fn text(path: &std::path::Path) -> String {
    path.to_string_lossy().into_owned()
}

fn network<'a>(application_id: &'a str, traffic_id: &'a str) -> NetworkActivationRequest<'a> {
    NetworkActivationRequest { host: "127.0.0.1", port: 8_888, traffic_id, application_id, ca_certificate_path: None }
}

#[tokio::test]
async fn camera_and_network_share_the_hooks_without_clearing_each_other() {
    let fixture = Fixture::new();
    let executor = StatefulExecutor::with_live(&[]);
    let coordinator = fixture.coordinator(&executor);
    let owner = HookOwnerIdentity::new("session-shared", 7);

    coordinator.activate_network(DEVICE, &owner, network("com.example.Network", "capture-shared")).await.unwrap();
    let camera = coordinator.activate_camera(DEVICE, &owner, "com.example.Camera", &fixture.frame()).await.unwrap();

    assert_eq!(camera.config_path, text(&fixture.paths.camera_config));
    assert_eq!(camera.handshake_path, text(&fixture.paths.camera_handshake));
    assert!(camera.requires_relaunch);
    assert_eq!(executor.variable("DYLD_INSERT_LIBRARIES"), Some(text(&fixture.dylib())));
    assert_eq!(executor.variable("TRAIL_PROXY_CONFIG"), Some(text(&fixture.paths.network_config)));
    assert_eq!(executor.variable("TRAIL_CAMERA_CONFIG"), Some(text(&fixture.paths.camera_config)));
    assert_eq!(executor.variable("TRAIL_HOOKS_BUNDLE_IDS").as_deref(), Some("com.example.Camera,com.example.Network"));

    coordinator.deactivate_camera(DEVICE, &owner).await.unwrap();
    coordinator.deactivate_camera(DEVICE, &owner).await.unwrap();

    assert_eq!(executor.variable("DYLD_INSERT_LIBRARIES"), Some(text(&fixture.dylib())));
    assert_eq!(executor.variable("TRAIL_PROXY_CONFIG"), Some(text(&fixture.paths.network_config)));
    assert_eq!(executor.variable("TRAIL_CAMERA_CONFIG"), None);
    assert_eq!(executor.variable("TRAIL_HOOKS_BUNDLE_IDS").as_deref(), Some("com.example.Network"));
    assert_eq!(fixture.camera_config(), json!({ "enabled": false }));

    coordinator.deactivate_network(DEVICE, &owner).await.unwrap();
    assert!(executor.environment().is_empty());
}

#[tokio::test]
async fn the_camera_handshake_is_fenced_by_owner_app_and_process() {
    let fixture = Fixture::new();
    let executor = StatefulExecutor::with_live(&[4_242]);
    let coordinator = fixture.coordinator(&executor);
    let owner = HookOwnerIdentity::new("session-probe", 3);
    coordinator.activate_camera(DEVICE, &owner, "com.example.Camera", &fixture.frame()).await.unwrap();
    fixture.write_handshake("com.example.Camera", 4_242, &owner);
    let probe = |expected| coordinator.probe_camera(DEVICE, &owner, "com.example.Camera", expected);

    let verified = probe(Some(4_242)).await.unwrap();
    assert!(verified.verified);
    assert_eq!(verified.process_id, Some(4_242));
    assert_eq!(verified.reason, None);

    let owned = probe(None).await.unwrap();
    assert!(owned.verified);
    assert_eq!(owned.process_id, Some(4_242));

    let old = probe(Some(4_243)).await.unwrap();
    assert!(!old.verified);
    assert_eq!(old.reason, Some("camera-handshake-mismatch"));

    fixture.write_handshake("com.example.Camera", 4_242, &HookOwnerIdentity::new("session-probe", 2));
    let stale = probe(Some(4_242)).await.unwrap();
    assert!(!stale.verified);
    assert_eq!(stale.reason, Some("camera-handshake-mismatch"));

    let other = HookOwnerIdentity::new("stale", 2);
    let error = coordinator.probe_camera(DEVICE, &other, "com.example.Camera", None).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::SessionStale);
}

#[tokio::test]
async fn reconfiguration_carries_only_a_live_handshake_of_the_same_app() {
    let fixture = Fixture::new();
    let executor = StatefulExecutor::with_live(&[4_242]);
    let first = HookOwnerIdentity::new("session-one", 1);
    let second = HookOwnerIdentity::new("session-two", 2);
    let original = fixture.coordinator(&executor);
    original.activate_camera(DEVICE, &first, "com.example.Camera", &fixture.frame()).await.unwrap();
    fixture.write_handshake("com.example.Camera", 4_242, &first);

    // A restarted daemon configures the same app for its own Session: the process that loaded the
    // hook is still there, so it is still proven, for the new owner.
    let restarted = fixture.coordinator(&executor);
    restarted.activate_camera(DEVICE, &second, "com.example.Camera", &fixture.frame()).await.unwrap();
    let carried = restarted.probe_camera(DEVICE, &second, "com.example.Camera", None).await.unwrap();
    assert!(carried.verified);
    assert_eq!(carried.process_id, Some(4_242));

    let third = HookOwnerIdentity::new("session-three", 3);
    restarted.activate_camera(DEVICE, &third, "com.example.Other", &fixture.frame()).await.unwrap();
    assert!(!fixture.paths.camera_handshake.exists());

    fixture.write_handshake("com.example.Other", 9_999, &third);
    let fourth = HookOwnerIdentity::new("session-four", 4);
    restarted.activate_camera(DEVICE, &fourth, "com.example.Other", &fixture.frame()).await.unwrap();
    assert!(!fixture.paths.camera_handshake.exists());
}

#[tokio::test]
async fn an_older_generation_cannot_replace_the_camera_owner() {
    let fixture = Fixture::new();
    let executor = StatefulExecutor::with_live(&[]);
    let coordinator = fixture.coordinator(&executor);
    let current = HookOwnerIdentity::new("session-current", 9);
    coordinator.activate_camera(DEVICE, &current, "com.example.Current", &fixture.frame()).await.unwrap();
    let original = std::fs::read(&fixture.paths.camera_config).unwrap();

    let stale = HookOwnerIdentity::new("session-stale", 8);
    let error =
        coordinator.activate_camera(DEVICE, &stale, "com.example.Stale", "/Users/dev/stale.bgra").await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::SessionStale);
    assert_eq!(std::fs::read(&fixture.paths.camera_config).unwrap(), original);
    assert_eq!(executor.variable("TRAIL_HOOKS_BUNDLE_IDS").as_deref(), Some("com.example.Current"));
}

#[tokio::test]
async fn a_failed_camera_activation_restores_network_and_camera_files() {
    let fixture = Fixture::new();
    let executor = StatefulExecutor::with_live(&[]);
    let coordinator = fixture.coordinator(&executor);
    let owner = HookOwnerIdentity::new("session-rollback", 4);
    coordinator.activate_network(DEVICE, &owner, network("com.example.Network", "capture-rollback")).await.unwrap();
    executor.fail_next_mutation_of("TRAIL_CAMERA_CONFIG");

    let error = coordinator.activate_camera(DEVICE, &owner, "com.example.Camera", &fixture.frame()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(executor.variable("TRAIL_PROXY_CONFIG"), Some(text(&fixture.paths.network_config)));
    assert_eq!(executor.variable("TRAIL_CAMERA_CONFIG"), None);
    assert_eq!(executor.variable("TRAIL_HOOKS_BUNDLE_IDS").as_deref(), Some("com.example.Network"));
    assert!(!fixture.paths.camera_config.exists());
    assert!(!fixture.paths.camera_handshake.exists());
}

#[tokio::test]
async fn a_new_coordinator_does_not_take_the_environment_as_ownership() {
    let fixture = Fixture::new();
    let executor = StatefulExecutor::with_live(&[]);
    let owner = HookOwnerIdentity::new("session-before-restart", 5);
    let original = fixture.coordinator(&executor);
    original.activate_camera(DEVICE, &owner, "com.example.Camera", &fixture.frame()).await.unwrap();
    let environment = executor.environment();

    let error = fixture.coordinator(&executor).deactivate_camera(DEVICE, &owner).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::SessionStale);
    assert_eq!(executor.environment(), environment);
}
