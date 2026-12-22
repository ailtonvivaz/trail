//! The root command: daemon, device list, device selection, Sessions and the command surface.

#[macro_use]
mod support;

use std::path::Path;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use futures_util::StreamExt;
use serde_json::{Value, json};
use support::{Harness, locked, parsed, run};
use tokio::sync::mpsc;
use trail_api as api;
use trail_cli::environment::{CommandSessionHold, DaemonEnvironment, StreamClose};
use trail_client::{
    DaemonStatus, RunningDaemon, TrailClientError, TrailClientErrorCode, TrailClientResult,
};
use trail_client_models::{
    DaemonShutdownResult, DeviceDescriptor, DeviceEnvironment, DeviceList, DeviceLockState, DeviceObservedState,
    DevicePlatform, DevicePresence, DeviceTransport, DeviceUsage, DeviceUsageState, HostPlatformSetup,
    HostPlatformSetupReason, PhysicalDeviceConnection, ResponseMetadata, SafeDiagnostic, ScreenReaderKind,
    ScreenReaderState, SessionHealth, SessionHoldEvent, SessionHoldReleaseReason, SessionList, SessionProbeResult,
    SessionReadiness, SessionSnapshot, SessionState, TrailErrorDetail, TrailProtocolVersion,
};

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "correlation-test".to_owned() }
}

fn running_daemon() -> RunningDaemon {
    RunningDaemon {
        daemon_boot_id: "daemon-test".to_owned(),
        process_id: 4_213,
        base_url: "http://127.0.0.1:43179".to_owned(),
        protocol_version: api::ProtocolVersion { major: 1, minor: 0 },
        product_version: None,
        executable: None,
    }
}

fn shutdown_result() -> DaemonShutdownResult {
    DaemonShutdownResult { accepted: true, daemon_boot_id: "daemon-test".to_owned(), metadata: metadata() }
}

fn device(id: &str, state: DeviceObservedState) -> DeviceDescriptor {
    DeviceDescriptor {
        device_id: id.to_owned(),
        reference: id.chars().take(7).collect(),
        platform: DevicePlatform::Ios,
        environment: DeviceEnvironment::Simulator,
        name: id.to_owned(),
        runtime: "iOS 27.2".to_owned(),
        hardware_model: None,
        model_name: None,
        manufacturer: None,
        observed_state: state,
        boot_identity: (state == DeviceObservedState::Started).then(|| format!("boot-{id}")),
        session_readiness: SessionReadiness::NotProbed,
        diagnostic: None,
        screen_reader: None,
        physical_connection: None,
        observed_monotonic_nanoseconds: 100,
        holder: None,
        presence: None,
        is_known: true,
        last_seen_milliseconds: None,
        last_transport: None,
        display_state: None,
        usage: None,
    }
}

fn device_list(devices: Vec<DeviceDescriptor>) -> DeviceList {
    DeviceList {
        devices,
        diagnostics: Vec::new(),
        not_configured: Vec::new(),
        configuration_required: false,
        metadata: metadata(),
    }
}

fn session(device_id: &str) -> SessionSnapshot {
    SessionSnapshot {
        device_id: device_id.to_owned(),
        session_id: "session-test".to_owned(),
        daemon_boot_id: "daemon-test".to_owned(),
        generation: 1,
        boot_identity: Some(format!("boot-{device_id}")),
        state: SessionState::Ready,
        readiness: SessionReadiness::Ready,
        owners: Vec::new(),
        claims: Vec::new(),
        refcount: 1,
        health: SessionHealth::Healthy,
        created_monotonic_nanoseconds: 100,
        idle_since_monotonic_nanoseconds: None,
        last_failure: None,
        stale_release_count: 0,
    }
}

fn probe_result(device_lock: Option<DeviceLockState>) -> SessionProbeResult {
    SessionProbeResult {
        session: session("ios:one"),
        released: true,
        round_trip_milliseconds: 2.5,
        device_lock,
        metadata: metadata(),
    }
}

/// Releases a fake hold: the first close yields the released event and ends the stream.
struct HoldLifecycle {
    release_calls: Mutex<usize>,
    events: Mutex<Option<mpsc::UnboundedSender<SessionHoldEvent>>>,
}

struct Releaser(Arc<HoldLifecycle>);

#[async_trait]
impl StreamClose for Releaser {
    async fn close(&self) -> TrailClientResult<()> {
        *locked(&self.0.release_calls) += 1;
        if let Some(events) = locked(&self.0.events).take() {
            let released = SessionHoldEvent::Released {
                sequence: 2,
                correlation_id: "correlation-hold".to_owned(),
                device_id: "ios:one".to_owned(),
                session_id: "session-test".to_owned(),
                reason: SessionHoldReleaseReason::ClientRequest,
            };
            events.send(released).unwrap();
        }
        Ok(())
    }
}

struct Backend {
    harness: Harness,
    status: DaemonStatus,
    shutdown: Option<DaemonShutdownResult>,
    devices: DeviceList,
    probe: SessionProbeResult,
    hold: Mutex<Option<CommandSessionHold>>,
}

impl Backend {
    fn new() -> Self {
        Self {
            harness: Harness::new(),
            status: DaemonStatus::Running(running_daemon()),
            shutdown: Some(shutdown_result()),
            devices: device_list(vec![device("ios:one", DeviceObservedState::Started)]),
            probe: probe_result(None),
            hold: Mutex::default(),
        }
    }

    fn stopped() -> Self {
        Self { status: DaemonStatus::Stopped, shutdown: None, ..Self::new() }
    }

    fn listing(devices: DeviceList) -> Self {
        Self { devices, ..Self::new() }
    }

    fn with_environment_device(mut self) -> Self {
        self.harness = self.harness.with_variable("TRAIL_DEVICE", "ios:environment");
        self
    }
}

#[async_trait]
impl DaemonEnvironment for Backend {
    async fn daemon_status(&self) -> TrailClientResult<DaemonStatus> {
        self.harness.record("daemonStatus");
        Ok(self.status.clone())
    }

    async fn ensure_daemon(&self) -> TrailClientResult<RunningDaemon> {
        self.harness.record("ensureDaemon");
        Ok(running_daemon())
    }

    async fn shutdown_daemon(&self) -> TrailClientResult<Option<DaemonShutdownResult>> {
        self.harness.record("shutdownDaemon");
        Ok(self.shutdown.clone())
    }

    async fn shutdown_daemon_and_devices(&self) -> TrailClientResult<Option<DaemonShutdownResult>> {
        self.harness.record("shutdownDaemonAndDevices");
        Ok(self.shutdown.clone())
    }

    async fn devices(&self) -> TrailClientResult<DeviceList> {
        self.harness.record("devices");
        Ok(self.devices.clone())
    }

    async fn sessions(&self) -> TrailClientResult<SessionList> {
        self.harness.record("sessions");
        Ok(SessionList { sessions: vec![session("ios:one")], metadata: metadata() })
    }

    async fn probe_session(&self, device_id: &str) -> TrailClientResult<SessionProbeResult> {
        self.harness.record(format!("probeSession:{device_id}"));
        Ok(self.probe.clone())
    }

    async fn open_session_hold(&self, device_id: &str) -> TrailClientResult<CommandSessionHold> {
        self.harness.record(format!("openSessionHold:{device_id}"));
        locked(&self.hold).take().ok_or_else(|| {
            TrailClientError::new(TrailClientErrorCode::Internal, "No fake Session hold was configured.")
        })
    }
}

command_environment!(Backend);
unused_families!(Backend:
    ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment,
    RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn json_lines(backend: &Backend) -> Vec<Value> {
    backend.harness.output().lines().map(|line| serde_json::from_str(line).unwrap()).collect()
}

#[tokio::test]
async fn daemon_status_and_stop_never_ensure_or_spawn_the_daemon() {
    let status = Backend::stopped();
    assert_eq!(run(&status, &["daemon", "status"]).await, 0);
    assert_eq!(status.harness.calls(), ["daemonStatus"]);
    assert_eq!(status.harness.output(), "Trail daemon is stopped.\n");

    let stop = Backend::stopped();
    assert_eq!(run(&stop, &["daemon", "stop"]).await, 0);
    assert_eq!(stop.harness.calls(), ["shutdownDaemon"]);
    assert_eq!(stop.harness.output(), "Trail daemon is already stopped.\n");
}

#[tokio::test]
async fn daemon_stop_shutdown_devices_shuts_the_devices_down_with_the_daemon() {
    let backend = Backend::new();
    assert_eq!(run(&backend, &["daemon", "stop", "--shutdown-devices"]).await, 0);
    assert_eq!(backend.harness.calls(), ["shutdownDaemonAndDevices"]);
    assert_eq!(backend.harness.output(), "Trail daemon shutdown was accepted.\n");
}

#[tokio::test]
async fn daemon_status_and_stop_emit_one_json_envelope_with_json() {
    let status = Backend::stopped();
    assert_eq!(run(&status, &["daemon", "status", "--json"]).await, 0);
    let envelope = status.harness.json();
    assert_eq!(envelope["command"], "daemon.status");
    assert_eq!(envelope["data"]["state"], "stopped");

    let stop = Backend::stopped();
    assert_eq!(run(&stop, &["daemon", "stop", "--json"]).await, 0);
    assert_eq!(stop.harness.json()["data"]["state"], "already_stopped");
}

#[tokio::test]
async fn daemon_start_delegates_to_ensure_daemon() {
    let backend = Backend::new();
    assert_eq!(run(&backend, &["daemon", "start"]).await, 0);

    assert_eq!(backend.harness.calls(), ["ensureDaemon"]);
    assert!(backend.harness.output().contains("Trail daemon is running."));
    assert_eq!(backend.harness.errors(), "");
}

#[tokio::test]
async fn finite_json_uses_one_stable_stdout_envelope_and_diagnostics_use_stderr() {
    let mut list = device_list(vec![device("ios:one", DeviceObservedState::Started)]);
    list.diagnostics = vec![SafeDiagnostic {
        code: "adapter_degraded".to_owned(),
        message: "One adapter is degraded.".to_owned(),
        fields: vec![TrailErrorDetail::new("adapterId", "android")],
    }];
    let backend = Backend::listing(list);

    assert_eq!(run(&backend, &["devices", "--json"]).await, 0);

    assert_eq!(backend.harness.calls(), ["devices"]);
    let lines = json_lines(&backend);
    assert_eq!(lines.len(), 1);
    assert_eq!(lines[0]["schemaVersion"], 1);
    assert_eq!(lines[0]["command"], "devices");
    assert_eq!(lines[0]["status"], "success");
    assert!(lines[0]["data"].is_object());
    assert!(backend.harness.errors().contains("diagnostic [adapter_degraded]"));
}

#[tokio::test]
async fn devices_list_json_data_is_the_brief_and_detail_is_not_an_option_any_more() {
    let brief = Backend::new();
    assert_eq!(run(&brief, &["devices", "list", "--json"]).await, 0);
    assert_eq!(
        brief.harness.json()["data"],
        json!({"devices": [{
            "ref": "ios:one",
            "name": "ios:one",
            "platform": "ios",
            "environment": "simulator",
            "state": "on",
            "use": "free",
        }]})
    );

    let refused = Backend::new();
    assert_eq!(run(&refused, &["devices", "--json", "--detail", "full"]).await, 64);
    assert_eq!(refused.harness.calls(), Vec::<String>::new());
}

#[tokio::test]
async fn devices_list_text_is_a_compact_table() {
    let mut phone = device("ios-device:one", DeviceObservedState::Started);
    phone.reference = "iPhone-1".to_owned();
    phone.name = "iPhone 17".to_owned();
    phone.environment = DeviceEnvironment::Physical;
    phone.screen_reader = Some(ScreenReaderState {
        enabled: true,
        reader: ScreenReaderKind::VoiceOver,
        variant: None,
        installed_variants: None,
        touch_reaches_reader: None,
    });
    phone.physical_connection = Some(PhysicalDeviceConnection {
        transports: vec![DeviceTransport::Network],
        active_transport: DeviceTransport::Network,
        hardware_model: "iPhone".to_owned(),
        wireless_set_up: None,
        network_address: None,
    });
    phone.presence = Some(DevicePresence::Connected);
    phone.usage = Some(DeviceUsage {
        state: DeviceUsageState::InUse,
        requested: true,
        active_operations: 0,
        failure_code: None,
        failure_reason: None,
        clients: Vec::new(),
    });
    let mut emulator = device("android:emu", DeviceObservedState::Stopped);
    emulator.reference = "emu".to_owned();
    emulator.name = "Pixel".to_owned();
    emulator.platform = DevicePlatform::Android;
    let mut list = device_list(vec![phone, emulator]);
    list.not_configured = vec![HostPlatformSetup {
        adapter_id: "android".to_owned(),
        platform: DevicePlatform::Android,
        reason: HostPlatformSetupReason::AndroidSdkNotFound,
    }];

    let table = Backend::listing(list);
    assert_eq!(run(&table, &["devices", "list"]).await, 0);
    let text = table.harness.output();
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines[0], "iPhone-1\ton\tios/physical(wifi)\tthisTrail\tiPhone 17\tvoiceOver on", "{text}");
    assert_eq!(lines[1], "emu\toff\tandroid/simulator\tfree\tPixel", "{text}");
    assert!(lines[2].starts_with("Android: not configured"), "{text}");

    let none = Backend::listing(device_list(Vec::new()));
    assert_eq!(run(&none, &["devices", "list"]).await, 0);
    assert_eq!(none.harness.output(), "No devices discovered.\n");

    let one = Backend::new();
    assert_eq!(run(&one, &["devices", "list"]).await, 0);
    assert_eq!(one.harness.output(), "ios:one\ton\tios/simulator\tfree\tios:one\n");
}

#[tokio::test]
async fn explicit_device_wins_over_trail_device() {
    let backend = Backend::new().with_environment_device();
    assert_eq!(run(&backend, &["session", "probe", "--device", "ios:explicit"]).await, 0);
    assert_eq!(backend.harness.calls(), ["probeSession:ios:explicit"]);
}

#[tokio::test]
async fn an_explicit_selector_is_forwarded_unchanged_without_a_discovery_preflight() {
    let backend = Backend::new().with_environment_device();
    assert_eq!(run(&backend, &["session", "probe", "--device", "ios:missing", "--json"]).await, 0);
    assert_eq!(backend.harness.calls(), ["probeSession:ios:missing"]);
}

#[tokio::test]
async fn the_trail_device_selector_is_forwarded_unchanged_without_a_discovery_preflight() {
    let backend = Backend::new().with_environment_device();
    assert_eq!(run(&backend, &["session", "probe", "--json"]).await, 0);
    assert_eq!(backend.harness.calls(), ["probeSession:ios:environment"]);
}

/// A process with no client instance ID, as the Swift fake has none: the selector is `@started`.
fn unconfigured_selection() -> Backend {
    let mut backend = Backend::new();
    backend.harness.client_instance_id = Mutex::new(None);
    backend
}

#[tokio::test]
async fn without_explicit_configuration_the_daemon_resolves_the_sole_started_device() {
    let backend = unconfigured_selection();
    assert_eq!(run(&backend, &["session", "probe"]).await, 0);
    assert_eq!(backend.harness.calls(), ["probeSession:@started"]);
}

#[tokio::test]
async fn session_probe_reports_the_lock_and_leaves_unlocking_to_the_owner() {
    let mut human = Backend::new();
    human.probe = probe_result(Some(DeviceLockState::Locked));
    assert_eq!(run(&human, &["session", "probe"]).await, 0);
    let text = human.harness.output();
    assert!(text.contains("Device lock: locked"));
    assert!(text.contains("let the owner unlock it privately"));
    assert!(text.contains("Never request, enter or store the PIN"));

    let mut json = Backend::new();
    json.probe = probe_result(Some(DeviceLockState::Locked));
    assert_eq!(run(&json, &["session", "probe", "--json"]).await, 0);
    assert_eq!(json.harness.json()["data"]["deviceLock"], "locked");
}

#[tokio::test]
async fn implicit_selection_is_one_request_and_leaves_ambiguity_to_the_daemon() {
    let backend = unconfigured_selection();
    assert_eq!(run(&backend, &["session", "probe", "--json"]).await, 0);
    assert_eq!(backend.harness.calls(), ["probeSession:@started"]);
}

#[tokio::test]
async fn the_ctrl_c_path_explicitly_releases_the_hold_and_json_mode_emits_ndjson_events() {
    let (sender, receiver) = mpsc::unbounded_channel();
    sender
        .send(SessionHoldEvent::Acquired {
            sequence: 1,
            correlation_id: "correlation-hold".to_owned(),
            session: Box::new(session("ios:one")),
        })
        .unwrap();
    let lifecycle = Arc::new(HoldLifecycle { release_calls: Mutex::new(0), events: Mutex::new(Some(sender)) });
    let events = futures_util::stream::unfold(receiver, |mut receiver| async move {
        receiver.recv().await.map(|event| (Ok(event), receiver))
    });

    let mut backend = Backend::new();
    *locked(&backend.hold) = Some(CommandSessionHold {
        acquired_session: session("ios:one"),
        events: events.boxed(),
        releaser: Box::new(Releaser(Arc::clone(&lifecycle))),
    });
    let interrupt = Arc::new(tokio::sync::Notify::new());
    interrupt.notify_one();
    backend.harness.interrupt = Some(interrupt);

    assert_eq!(run(&backend, &["session", "hold", "--device", "ios:one", "--json"]).await, 0);

    assert_eq!(*locked(&lifecycle.release_calls), 1);
    assert_eq!(backend.harness.calls(), ["openSessionHold:ios:one"]);
    let lines = json_lines(&backend);
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0]["type"], "session.acquired");
    assert_eq!(lines[1]["type"], "session.released");
    assert_eq!(lines[0]["command"], "session.hold");
    assert_eq!(lines[1]["command"], "session.hold");
}

#[test]
fn removed_legacy_style_commands_are_not_parseable() {
    for arguments in [
        &["use", "ios:one"][..],
        &["session", "release"][..],
        &["boot", "ios:one"][..],
        &["open", "app.example"][..],
        &["devices", "--device", "ios:one"][..],
    ] {
        assert!(parsed(arguments).is_err(), "unexpectedly parsed: {arguments:?}");
    }
}

#[test]
fn the_command_line_has_no_dependency_on_runtime_daemon_or_platform_adapters() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let manifest = std::fs::read_to_string(root.join("Cargo.toml")).unwrap();
    for forbidden in ["trail-runtime", "trail-daemon", "trail-ios"] {
        assert!(!manifest.contains(forbidden), "forbidden dependency {forbidden}");
    }
    for entry in std::fs::read_dir(root.join("src")).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_none_or(|extension| extension != "rs") {
            continue;
        }
        let source = std::fs::read_to_string(&path).unwrap();
        for forbidden in ["trail_runtime", "trail_daemon", "trail_ios"] {
            assert!(!source.contains(forbidden), "forbidden import in {}", path.display());
        }
    }
}
