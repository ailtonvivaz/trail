use std::path::PathBuf;

use futures_util::FutureExt as _;
use serde_json::{Value, json};
use trail_base::DeviceNamespace;
use trail_ios_toolchain::SimulatorCommand;
use trail_location::LocationAppliedStateStore;
use trail_network::NetworkProxyConfiguration;
use trail_tools::{NetworkToolProvider, TrailToolbox};

use super::*;
use crate::IosSimulatorNetworkTool;
use crate::hooks_operations::NetworkActivationRequest;
use crate::test_support::{Outcome, ScriptedExecutor, Session, success};

const DEVICE: &str = "IOS-NETWORK-TEST";
const TIMEOUT: Duration = Duration::from_nanos(123_456_789);

struct Fixture {
    root: tempfile::TempDir,
    configuration: IosSimulatorConfiguration,
    paths: IosSimulatorHooksPaths,
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let mut configuration = IosSimulatorConfiguration::new(root.path());
        configuration.xcrun_path = "/usr/bin/xcrun-network-tools-test".into();
        let paths = IosSimulatorHooksPaths::new(&configuration, DEVICE);
        std::fs::create_dir_all(&paths.directory).unwrap();
        Self { root, configuration, paths }
    }

    fn dylib(&self) -> PathBuf {
        self.root.path().join("TrailHooks.dylib")
    }

    fn coordinator(&self, executor: &Arc<ScriptedExecutor>) -> IosSimulatorHooksCoordinator {
        let dylib = self.dylib();
        IosSimulatorHooksCoordinator::new(self.configuration.clone(), executor.clone())
            .timeout(TIMEOUT)
            .dylib_resolver(Arc::new(move || {
                let dylib = dylib.clone();
                async move { Ok(Some(dylib)) }.boxed()
            }))
            .process_liveness(Arc::new(|_: i64, _: &str| false))
    }

    fn simctl(&self, arguments: &[&str]) -> SimulatorCommand {
        let mut all = vec!["simctl"];
        all.extend_from_slice(arguments);
        SimulatorCommand::new(self.configuration.xcrun_path.clone(), all).output_limit_bytes(64 * 1_024)
    }

    fn launchctl(&self, arguments: &[&str]) -> SimulatorCommand {
        let mut all = vec!["spawn", DEVICE, "launchctl"];
        all.extend_from_slice(arguments);
        self.simctl(&all)
    }

    fn reads(&self) -> Vec<SimulatorCommand> {
        ["DYLD_INSERT_LIBRARIES", "TRAIL_HOOKS_BUNDLE_IDS", "TRAIL_PROXY_CONFIG", "TRAIL_CAMERA_CONFIG"]
            .map(|name| self.launchctl(&["getenv", name]))
            .to_vec()
    }

    fn network_config(&self) -> Value {
        serde_json::from_slice(&std::fs::read(&self.paths.network_config).unwrap()).unwrap()
    }
}

fn text(path: &std::path::Path) -> String {
    path.to_string_lossy().into_owned()
}

fn legacy_owner() -> HookOwnerIdentity {
    HookOwnerIdentity::new("legacy-network", 0)
}

fn request<'a>(application_id: &'a str, ca: Option<&'a str>) -> NetworkActivationRequest<'a> {
    NetworkActivationRequest {
        host: "proxy.internal",
        port: 9_999,
        traffic_id: "traffic-order",
        application_id,
        ca_certificate_path: ca,
    }
}

#[tokio::test]
async fn the_tool_configures_network_with_the_session_identity() {
    let fixture = Fixture::new();
    let executor = ScriptedExecutor::new((0..7).map(|_| success("")));
    let tool = Arc::new(IosSimulatorNetworkTool::new(fixture.coordinator(&executor)));
    let toolbox = TrailToolbox::new(vec![tool], Arc::new(LocationAppliedStateStore::new(None))).unwrap();
    let session = Session::open(DeviceNamespace::IosSimulator, DEVICE).await;
    let proxy =
        NetworkProxyConfiguration::new("localhost", 8_888, None, "traffic-provider", "com.example.Provider").unwrap();

    let result = toolbox.configure_network_proxy(&proxy, session.access()).await.unwrap();

    let context = session.context();
    assert_eq!(&result.device_id, context.device_id());
    assert_eq!(result.session_id, context.session_id());
    assert_eq!(result.generation, context.generation());
    assert_eq!(result.proxy, "localhost:8888");
    assert_eq!(result.mechanism, "dyld-hooks");
    assert!(!result.ca_installed);
    assert!(result.requires_relaunch);
    assert_eq!(executor.invocations().len(), 7);
    assert!(executor.invocations().iter().all(|(_, timeout)| *timeout == TIMEOUT));
    let config = fixture.network_config();
    assert_eq!(config["enabled"], json!(true));
    assert_eq!(config["host"], json!("localhost"));
    assert_eq!(config["port"], json!(8_888));
    assert_eq!(config["captureId"], json!("traffic-provider"));
    assert_eq!(config["applicationId"], json!("com.example.Provider"));
    assert_eq!(config["handshakePath"], json!(text(&fixture.paths.network_handshake)));
}

#[tokio::test]
async fn activation_orders_the_certificate_and_environment_changes() {
    let fixture = Fixture::new();
    std::fs::write(&fixture.paths.network_handshake, "stale").unwrap();
    let ca = "/Users/dev/trail-network-root-ca.pem";
    let executor = ScriptedExecutor::new([
        success("/previous/TrailHooks.dylib\n"),
        success("com.example.Existing,com.example.Camera\n"),
        success(""),
        success("/previous/camera.json\n"),
        success(""),
        success(""),
        success(""),
        success(""),
    ]);
    let coordinator = fixture.coordinator(&executor);

    let activation =
        coordinator.activate_network(DEVICE, &legacy_owner(), request("com.example.Network", Some(ca))).await.unwrap();

    assert_eq!(activation.proxy, "proxy.internal:9999");
    assert!(activation.ca_installed);
    assert!(!fixture.paths.network_handshake.exists());
    let mut expected = fixture.reads();
    expected.push(fixture.simctl(&["keychain", DEVICE, "add-root-cert", ca]));
    expected.push(fixture.launchctl(&[
        "setenv",
        "TRAIL_HOOKS_BUNDLE_IDS",
        "com.example.Camera,com.example.Existing,com.example.Network",
    ]));
    expected.push(fixture.launchctl(&["setenv", "TRAIL_PROXY_CONFIG", &text(&fixture.paths.network_config)]));
    expected.push(fixture.launchctl(&["setenv", "DYLD_INSERT_LIBRARIES", &text(&fixture.dylib())]));
    assert_eq!(executor.commands(), expected);
    let config = fixture.network_config();
    assert_eq!(config["host"], json!("proxy.internal"));
    assert_eq!(config["port"], json!(9_999));
    assert_eq!(config["captureId"], json!("traffic-order"));
}

#[tokio::test]
async fn clearing_network_keeps_a_camera_environment() {
    let fixture = Fixture::new();
    let executor = ScriptedExecutor::new([
        success(""),
        success(&text(&fixture.dylib())),
        success("com.example.Camera,com.example.Network"),
        success(&text(&fixture.paths.network_config)),
        success("/active/camera.json"),
    ]);

    fixture.coordinator(&executor).deactivate_network_of_any_owner(DEVICE).await.unwrap();

    let mut expected = vec![fixture.launchctl(&["unsetenv", "TRAIL_PROXY_CONFIG"])];
    expected.extend(fixture.reads());
    assert_eq!(executor.commands(), expected);
    assert_eq!(fixture.network_config(), json!({ "enabled": false }));
}

#[tokio::test]
async fn clearing_the_last_owner_removes_the_dylib_and_allowlist() {
    let fixture = Fixture::new();
    let executor = ScriptedExecutor::new([
        success(""),
        success(&text(&fixture.dylib())),
        success("com.example.Network"),
        success(&text(&fixture.paths.network_config)),
        success(""),
        success(""),
        success(""),
    ]);

    fixture.coordinator(&executor).deactivate_network_of_any_owner(DEVICE).await.unwrap();

    let mut expected = vec![fixture.launchctl(&["unsetenv", "TRAIL_PROXY_CONFIG"])];
    expected.extend(fixture.reads());
    expected.push(fixture.launchctl(&["unsetenv", "DYLD_INSERT_LIBRARIES"]));
    expected.push(fixture.launchctl(&["unsetenv", "TRAIL_HOOKS_BUNDLE_IDS"]));
    assert_eq!(executor.commands(), expected);
    assert_eq!(fixture.network_config()["enabled"], json!(false));
}

#[tokio::test]
async fn a_failed_change_restores_the_files_and_the_whole_environment() {
    let fixture = Fixture::new();
    std::fs::write(&fixture.paths.network_config, "previous-network-config").unwrap();
    std::fs::write(&fixture.paths.network_handshake, "previous-network-handshake").unwrap();
    let executor = ScriptedExecutor::new([
        success("/previous/hooks.dylib"),
        success("com.example.Previous"),
        success("/previous/network.json"),
        success(""),
        success(""),
        Outcome::Exit(17),
        success(""),
        success(""),
        success(""),
        success(""),
    ]);

    let error = fixture
        .coordinator(&executor)
        .activate_network(DEVICE, &legacy_owner(), request("com.example.Failure", None))
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
    assert_eq!(
        error,
        TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The iOS Simulator hook environment mutation failed."
        )
        .retryable(true)
        .detail("device", DEVICE)
    );
    let mut expected = fixture.reads();
    for arguments in [
        &["setenv", "TRAIL_HOOKS_BUNDLE_IDS", "com.example.Failure,com.example.Previous"][..],
        &["setenv", "TRAIL_PROXY_CONFIG", &text(&fixture.paths.network_config)],
        &["setenv", "TRAIL_HOOKS_BUNDLE_IDS", "com.example.Previous"],
        &["setenv", "TRAIL_PROXY_CONFIG", "/previous/network.json"],
        &["unsetenv", "TRAIL_CAMERA_CONFIG"],
        &["setenv", "DYLD_INSERT_LIBRARIES", "/previous/hooks.dylib"],
    ] {
        expected.push(fixture.launchctl(arguments));
    }
    assert_eq!(executor.commands(), expected);
    assert_eq!(std::fs::read_to_string(&fixture.paths.network_config).unwrap(), "previous-network-config");
    assert_eq!(std::fs::read_to_string(&fixture.paths.network_handshake).unwrap(), "previous-network-handshake");
}

#[tokio::test]
async fn a_dropped_activation_rolls_back() {
    let fixture = Fixture::new();
    let executor = ScriptedExecutor::new([
        success("/previous/cancel-hooks.dylib"),
        success("com.example.CancelPrevious"),
        success("/previous/cancel-network.json"),
        success("/previous/cancel-camera.json"),
        Outcome::SuspendUntilCancelled,
        success(""),
        success(""),
        success(""),
        success(""),
    ]);
    let coordinator = fixture.coordinator(&executor);
    let activating = coordinator.clone();
    let task = tokio::spawn(async move {
        activating.activate_network(DEVICE, &legacy_owner(), request("com.example.Cancel", None)).await
    });

    executor.suspended.notified().await;
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    // The device takes the next transaction only once the rollback finished.
    drop(coordinator.transaction(DEVICE).await);

    let mut expected = fixture.reads();
    for arguments in [
        &["setenv", "TRAIL_HOOKS_BUNDLE_IDS", "com.example.Cancel,com.example.CancelPrevious"][..],
        &["setenv", "TRAIL_HOOKS_BUNDLE_IDS", "com.example.CancelPrevious"],
        &["setenv", "TRAIL_PROXY_CONFIG", "/previous/cancel-network.json"],
        &["setenv", "TRAIL_CAMERA_CONFIG", "/previous/cancel-camera.json"],
        &["setenv", "DYLD_INSERT_LIBRARIES", "/previous/cancel-hooks.dylib"],
    ] {
        expected.push(fixture.launchctl(arguments));
    }
    assert_eq!(executor.commands(), expected);
    assert!(!fixture.paths.network_config.exists());
    assert!(!fixture.paths.network_handshake.exists());
}

#[tokio::test]
async fn the_probe_needs_a_matching_handshake_and_a_live_process() {
    let fixture = Fixture::new();
    let executor = ScriptedExecutor::new([]);
    // Liveness is read on the host, never by a command spawned inside the Simulator.
    let liveness = Arc::new(std::sync::Mutex::new(vec![false, true]));
    let probed = Arc::new(std::sync::Mutex::new(Vec::new()));
    let (answers, seen) = (liveness.clone(), probed.clone());
    let coordinator =
        fixture.coordinator(&executor).process_liveness(Arc::new(move |process_id: i64, device: &str| {
            seen.lock().unwrap().push(format!("{device}:{process_id}"));
            answers.lock().unwrap().pop().unwrap_or(false)
        }));
    let handshake = json!({ "bundleId": "com.example.Probe", "captureId": "traffic-probe", "pid": 7_777 });
    std::fs::write(&fixture.paths.network_handshake, handshake.to_string()).unwrap();
    let probe = |traffic_id| coordinator.probe_network(DEVICE, None, traffic_id, "com.example.Probe");

    let verified = probe("traffic-probe").await.unwrap();
    assert!(verified.verified);
    assert_eq!(verified.traffic_id.as_deref(), Some("traffic-probe"));
    assert_eq!(verified.process_id, Some(7_777));
    assert_eq!(verified.reason, None);

    let mismatch = probe("traffic-other").await.unwrap();
    assert!(!mismatch.verified);
    assert_eq!(mismatch.reason, Some("network-handshake-mismatch"));

    let stopped = probe("traffic-probe").await.unwrap();
    assert!(!stopped.verified);
    assert_eq!(stopped.reason, Some("network-process-not-running"));

    std::fs::remove_file(&fixture.paths.network_handshake).unwrap();
    let unavailable = probe("traffic-probe").await.unwrap();
    assert!(!unavailable.verified);
    assert_eq!(unavailable.reason, Some("network-handshake-unavailable"));

    assert!(executor.invocations().is_empty());
    assert_eq!(*probed.lock().unwrap(), vec![format!("{DEVICE}:7777"); 2]);
}

#[tokio::test]
async fn the_tool_rejects_another_platform_before_any_command() {
    let fixture = Fixture::new();
    let executor = ScriptedExecutor::new([]);
    let tool = IosSimulatorNetworkTool::new(fixture.coordinator(&executor));
    let session = Session::open(DeviceNamespace::AndroidEmulator, "ANDROID-NETWORK-TEST").await;
    let proxy = NetworkProxyConfiguration::new("127.0.0.1", 8_080, None, "traffic-wrong", "com.example.Wrong").unwrap();

    let error = tool.configure_network_proxy(&proxy, &session.context()).await.unwrap_err();

    assert_eq!(
        error,
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "Network hooks require an iOS Simulator Session.")
            .detail("deviceId", session.device_id.as_str())
    );
    assert!(executor.invocations().is_empty());
}
