//! The network tool against a scripted device that keeps its proxy, mounts and boot.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use tokio::sync::Notify;
use tokio::task::JoinHandle;
use trail_android::AndroidRunningInstance;
use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android::tooling::{
    HostTool, HostToolResolution, HostToolResolutionError, HostToolSource, ResolutionErrorKind, ResolvedHostTool,
};
use trail_android_emulator::AndroidEmulatorConfiguration;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_network::{NetworkProxyConfiguration, NetworkProxyConfigurationPayload, NetworkProxyProbeRequest};
use trail_tools::{ToolCapabilityStatus, ToolSessionContext};

use super::{AndroidNetworkCoordinator, AndroidNetworkOwnerIdentity};
use crate::{
    AndroidCameraEmulatorLocating, AndroidCameraEmulatorTarget, AndroidEmulatorPlatform, AndroidEmulatorToolsProvider,
};

const APPLICATION: &str = "com.example.Network";
const BOOT: &str = "boot-network-test";
const CA_PATH: &str = "/tmp/trail-ca.pem";

#[derive(Default)]
struct DeviceState {
    commands: Vec<AndroidCommand>,
    shell_scripts: Vec<String>,
    proxy: Option<String>,
    ca_mounted_globally: bool,
    ca_namespace_pids: BTreeSet<String>,
    api_level: u32,
    image_flavor: String,
    zygote_pids: Vec<String>,
    application_pids: Vec<String>,
    boot_identity: String,
    open_ssl_hash: Option<String>,
    root_effective: bool,
    /// adbd starts as shell and is root only after `adb root`.
    root_after_restart: bool,
    suspend_after_proxy_value: Option<String>,
    fail_once_containing: Option<String>,
}

struct FakeDevice {
    state: Mutex<DeviceState>,
    suspended: Notify,
}

fn success(output: impl Into<String>) -> CommandResult {
    CommandResult {
        termination: CommandTermination::Exited(0),
        standard_output: output.into(),
        standard_error: String::new(),
    }
}

fn failure() -> CommandResult {
    CommandResult {
        termination: CommandTermination::Exited(17),
        standard_output: String::new(),
        standard_error: "scripted failure".to_owned(),
    }
}

fn words(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

impl FakeDevice {
    fn new(api_level: u32) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(DeviceState {
                api_level,
                image_flavor: "sdk_gphone64_arm64-userdebug".to_owned(),
                boot_identity: BOOT.to_owned(),
                root_effective: true,
                ..DeviceState::default()
            }),
            suspended: Notify::new(),
        })
    }

    fn state(&self) -> MutexGuard<'_, DeviceState> {
        self.state.lock().unwrap()
    }

    fn with(self: Arc<Self>, change: impl FnOnce(&mut DeviceState)) -> Arc<Self> {
        change(&mut self.state());
        self
    }

    fn proxy(&self) -> Option<String> {
        self.state().proxy.clone()
    }

    fn ran(&self, matches: impl Fn(&[String]) -> bool) -> bool {
        self.state().commands.iter().any(|command| matches(&command.arguments))
    }

    fn scripted(&self, matches: impl Fn(&str) -> bool) -> bool {
        self.state().shell_scripts.iter().any(|script| matches(script))
    }
}

fn namespace_pid(script: &str) -> Option<String> {
    let (_, rest) = script.split_once("/proc/")?;
    rest.split_once("/ns/mnt").map(|(pid, _)| pid.to_owned())
}

fn shell_result(state: &mut DeviceState, script: &str) -> CommandResult {
    let found = |present: bool| if present { success("") } else { failure() };
    if script.contains("pidof zygote zygote64") {
        return success(state.zygote_pids.join(" "));
    }
    if script.contains("pidof 'com.example.Network'") {
        return success(state.application_pids.join(" "));
    }
    if script.starts_with("[ -e ") {
        return found(state.ca_mounted_globally);
    }
    if script.contains(" -- ls ") {
        return found(namespace_pid(script).is_some_and(|pid| state.ca_namespace_pids.contains(&pid)));
    }
    if script.contains("nsenter --mount=") && script.contains("mount -o bind") {
        state.ca_namespace_pids.extend(namespace_pid(script));
    } else if script.starts_with("mount -o bind") {
        state.ca_mounted_globally = true;
    } else if script.contains("nsenter --mount=") && script.contains(" -- umount ") {
        if let Some(pid) = namespace_pid(script) {
            state.ca_namespace_pids.remove(&pid);
        }
    } else if script.starts_with("umount ") {
        state.ca_mounted_globally = false;
    }
    success("")
}

impl CommandRunner for FakeDevice {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        let suspend = {
            let mut state = self.state();
            state.commands.push(command.clone());
            if command.executable.as_os_str() == "openssl" {
                return Ok(success(state.open_ssl_hash.as_ref().map(|hash| format!("{hash}\n")).unwrap_or_default()));
            }
            let joined = command.arguments.join(" ");
            if state.fail_once_containing.as_ref().is_some_and(|fragment| joined.contains(fragment.as_str())) {
                state.fail_once_containing = None;
                return Ok(failure());
            }
            if let Some(index) = command.arguments.iter().position(|argument| argument == "-c")
                && let Some(framed) = command.arguments.get(index + 1)
            {
                let Some(script) = framed.strip_prefix('\'').and_then(|rest| rest.strip_suffix('\'')) else {
                    return Ok(failure());
                };
                let script = script.replace("'\\''", "'");
                state.shell_scripts.push(script.clone());
                return Ok(shell_result(&mut state, &script));
            }
            let tail: Vec<&str> = command.arguments.iter().skip(2).map(String::as_str).collect();
            match tail.as_slice() {
                ["shell", "getprop", "ro.build.version.sdk"] => return Ok(success(format!("{}\n", state.api_level))),
                ["shell", "getprop", "ro.build.flavor"] => return Ok(success(format!("{}\n", state.image_flavor))),
                ["shell", "settings", "get", "global", "http_proxy"] => {
                    return Ok(success(format!("{}\n", state.proxy.as_deref().unwrap_or("null"))));
                }
                ["shell", "settings", "put", "global", "http_proxy", value] => {
                    state.proxy = Some((*value).to_owned());
                    state.suspend_after_proxy_value.as_deref() == Some(*value)
                }
                ["shell", "settings", "delete", "global", "http_proxy"] => {
                    state.proxy = None;
                    false
                }
                ["root"] => {
                    state.root_after_restart = false;
                    false
                }
                ["shell", "id"] => {
                    let uid = if state.root_effective && !state.root_after_restart { "0(root)" } else { "2000(shell)" };
                    return Ok(success(format!("uid={uid} gid={uid}\n")));
                }
                ["shell", "cat", "/proc/sys/kernel/random/boot_id"] => {
                    return Ok(success(format!("{}\n", state.boot_identity)));
                }
                _ => false,
            }
        };
        if suspend {
            self.suspended.notify_one();
            std::future::pending::<()>().await;
        }
        Ok(success(""))
    }
}

fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_9_API_36").unwrap()
}

fn instance() -> AndroidRunningInstance {
    AndroidRunningInstance::new(device_id(), "emulator-5554", BOOT)
}

fn owner() -> AndroidNetworkOwnerIdentity {
    AndroidNetworkOwnerIdentity::new("session-network", 1)
}

fn coordinator(device: &Arc<FakeDevice>) -> Arc<AndroidNetworkCoordinator> {
    Arc::new(
        AndroidNetworkCoordinator::new("/sdk/platform-tools/adb", device.clone(), Duration::from_millis(123))
            .with_certificate_file_name_resolver(Arc::new(|_: &str| Ok("abc12345.0".to_owned()))),
    )
}

fn request(host: &str, port: i64, ca: bool, traffic_id: &str) -> NetworkProxyConfiguration {
    NetworkProxyConfiguration::new(host, port, ca.then(|| CA_PATH.to_owned()), traffic_id, APPLICATION).unwrap()
}

fn local(traffic_id: &str) -> NetworkProxyConfiguration {
    request("127.0.0.1", 8888, false, traffic_id)
}

fn probe_request(traffic_id: &str) -> NetworkProxyProbeRequest {
    NetworkProxyProbeRequest::new(traffic_id, APPLICATION).unwrap()
}

async fn confirmed() -> TrailResult<()> {
    Ok(())
}

async fn rejected() -> TrailResult<()> {
    Err(TrailError::new(TrailErrorCode::DeviceChanged, "Scripted Session instance confirmation failure.")
        .retryable(true))
}

async fn configure(
    coordinator: &AndroidNetworkCoordinator,
    request: NetworkProxyConfiguration,
) -> TrailResult<NetworkProxyConfigurationPayload> {
    coordinator.configure(&instance(), owner(), &request, confirmed()).await
}

fn spawn_configure(
    coordinator: &Arc<AndroidNetworkCoordinator>,
    request: NetworkProxyConfiguration,
) -> JoinHandle<TrailResult<NetworkProxyConfigurationPayload>> {
    let coordinator = coordinator.clone();
    tokio::spawn(async move { configure(&coordinator, request).await })
}

async fn abort(task: JoinHandle<TrailResult<NetworkProxyConfigurationPayload>>) {
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
}

async fn wait_for_queue_depth(coordinator: &AndroidNetworkCoordinator, depth: usize) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while coordinator.transaction_queue_depth(&device_id()) != depth {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn preparing_restarts_adb_as_root_once_and_only_where_the_image_allows_it() {
    let roots = |device: &FakeDevice| {
        device.state().commands.iter().filter(|command| command.arguments.last().is_some_and(|w| w == "root")).count()
    };
    let device = FakeDevice::new(36).with(|state| state.root_after_restart = true);
    let coordinator = coordinator(&device);
    assert!(coordinator.prepare(&instance()).await.unwrap());
    assert!(!coordinator.prepare(&instance()).await.unwrap());
    assert_eq!(roots(&device), 1);

    let play = FakeDevice::new(36).with(|state| {
        state.root_after_restart = true;
        state.image_flavor = "sdk_gphone64_x86_64_playstore-user".to_owned();
    });
    assert!(!self::coordinator(&play).prepare(&instance()).await.unwrap());
    assert_eq!(roots(&play), 0);
}

#[tokio::test]
async fn configure_uses_the_global_proxy_and_reports_the_api_specific_mechanism() {
    let device = FakeDevice::new(33);

    let result = configure(&coordinator(&device), request("10.0.2.2", 8888, false, "traffic-global")).await.unwrap();

    assert_eq!(result.proxy, "10.0.2.2:8888");
    assert_eq!(result.mechanism, "android-system-ca");
    assert!(!result.ca_installed);
    assert!(result.requires_relaunch);
    assert_eq!(device.proxy().as_deref(), Some("10.0.2.2:8888"));
    let put = words(&["shell", "settings", "put", "global", "http_proxy", "10.0.2.2:8888"]);
    assert!(device.ran(|arguments| arguments.ends_with(&put)));
}

#[tokio::test]
async fn api_23_keeps_the_user_ca_hot_toggle() {
    let device = FakeDevice::new(23);

    let result = configure(&coordinator(&device), local("traffic-api-23")).await.unwrap();

    assert_eq!(result.mechanism, "android-user-ca");
    assert!(!result.requires_relaunch);
}

#[tokio::test]
async fn ca_requests_reject_google_play_images_before_any_change() {
    let device = FakeDevice::new(33).with(|state| state.image_flavor = "sdk_gphone64_arm64 Google Play".to_owned());

    let error =
        configure(&coordinator(&device), request("127.0.0.1", 8888, true, "traffic-play-ca")).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.detail_value("imageFlavor").is_some());
    assert_eq!(device.proxy(), None);
    assert!(!device.ran(|arguments| arguments.iter().any(|word| ["put", "delete", "root"].contains(&word.as_str()))));
}

#[tokio::test]
async fn proxy_only_configuration_works_on_a_non_root_google_play_image() {
    let device = FakeDevice::new(33).with(|state| {
        state.image_flavor = "sdk_gphone64_arm64 Google Play".to_owned();
        state.root_effective = false;
    });

    let result = configure(&coordinator(&device), request("10.0.2.2", 8080, false, "traffic-play")).await.unwrap();

    assert_eq!(result.proxy, "10.0.2.2:8080");
    assert!(!result.ca_installed);
    assert_eq!(device.proxy().as_deref(), Some("10.0.2.2:8080"));
    assert!(!device.ran(|arguments| arguments.iter().any(|word| word == "root" || word == "ro.build.flavor")));
}

#[tokio::test]
async fn ca_provisioning_binds_the_system_store_globally_and_in_zygote_namespaces() {
    let device = FakeDevice::new(33).with(|state| state.zygote_pids = words(&["101", "102"]));

    let result = configure(&coordinator(&device), request("127.0.0.1", 8888, true, "traffic-ca")).await.unwrap();

    assert!(result.ca_installed);
    assert!(device.state().ca_mounted_globally);
    assert_eq!(device.state().ca_namespace_pids, BTreeSet::from(["101".to_owned(), "102".to_owned()]));
    assert!(device.ran(|arguments| {
        arguments.iter().any(|word| word == "push")
            && arguments.iter().any(|word| word == "/data/local/tmp/trail-cacerts/abc12345.0")
    }));
    assert!(
        device
            .scripted(|script| { script.contains("/system/etc/security/cacerts") && script.contains("mount -o bind") })
    );
}

#[tokio::test]
async fn the_ca_file_name_is_openssls_legacy_subject_hash() {
    let device = FakeDevice::new(33).with(|state| {
        state.zygote_pids = words(&["151"]);
        state.open_ssl_hash = Some("deadbeef".to_owned());
    });
    let coordinator =
        AndroidNetworkCoordinator::new("/sdk/platform-tools/adb", device.clone(), Duration::from_millis(1));

    configure(&coordinator, request("127.0.0.1", 8888, true, "traffic-hash")).await.unwrap();

    let openssl = device
        .state()
        .commands
        .iter()
        .find(|command| command.executable.as_os_str() == "openssl")
        .map(|command| command.arguments.clone());
    assert_eq!(openssl, Some(words(&["x509", "-inform", "PEM", "-subject_hash_old", "-in", CA_PATH, "-noout"])));
    assert!(
        device.ran(|arguments| { arguments.iter().any(|word| word == "/data/local/tmp/trail-cacerts/deadbeef.0") })
    );
}

#[tokio::test]
async fn ca_provisioning_is_unavailable_when_adb_root_is_ineffective() {
    let device = FakeDevice::new(33).with(|state| state.root_effective = false);

    let error =
        configure(&coordinator(&device), request("127.0.0.1", 8888, true, "traffic-no-root")).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("requiredImage"), Some("google_apis/userdebug"));
    assert_eq!(device.proxy(), None);
}

#[tokio::test]
async fn ca_provisioning_is_retryably_unavailable_until_a_zygote_namespace_exists() {
    let device = FakeDevice::new(33);

    let error =
        configure(&coordinator(&device), request("127.0.0.1", 8888, true, "traffic-no-zygote")).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.retryable);
    assert!(!device.state().ca_mounted_globally);
    assert_eq!(device.proxy(), None);
}

#[tokio::test]
async fn the_whole_sh_c_payload_is_one_remote_word() {
    let device = FakeDevice::new(33).with(|state| state.zygote_pids = words(&["181"]));

    configure(&coordinator(&device), request("127.0.0.1", 8888, true, "traffic-shell")).await.unwrap();

    let framed = words(&["shell", "sh", "-c", "'pidof zygote zygote64 2>/dev/null || true'"]);
    assert!(device.ran(|arguments| arguments.ends_with(&framed)));
}

#[tokio::test]
async fn api_34_uses_the_conscrypt_apex_and_proves_a_running_app() {
    let device = FakeDevice::new(34).with(|state| {
        state.zygote_pids = words(&["201"]);
        state.application_pids = words(&["301"]);
    });

    let result = configure(&coordinator(&device), request("127.0.0.1", 8888, true, "traffic-apex")).await.unwrap();

    assert_eq!(result.mechanism, "android-apex-nsenter");
    assert!(!result.requires_relaunch);
    assert!(device.state().ca_namespace_pids.contains("301"));
    assert!(device.scripted(|script| {
        script.contains("/proc/301/ns/mnt") && script.contains("/apex/com.android.conscrypt/cacerts")
    }));
}

#[tokio::test]
async fn an_already_visible_ca_store_is_reused() {
    let device = FakeDevice::new(30).with(|state| {
        state.zygote_pids = words(&["401"]);
        state.ca_mounted_globally = true;
        state.ca_namespace_pids = BTreeSet::from(["401".to_owned()]);
    });

    configure(&coordinator(&device), request("127.0.0.1", 8888, true, "traffic-existing-ca")).await.unwrap();

    assert!(!device.ran(|arguments| arguments.iter().any(|word| word == "push")));
    assert!(!device.scripted(|script| script.contains("mount -o bind")));
}

#[tokio::test]
async fn a_configure_failure_rolls_the_proxy_and_the_new_ca_back() {
    let device = FakeDevice::new(33).with(|state| {
        state.proxy = Some("previous.proxy:7777".to_owned());
        state.zygote_pids = words(&["501"]);
        state.fail_once_containing = Some("settings put global http_proxy 10.0.2.2:8888".to_owned());
    });

    let error =
        configure(&coordinator(&device), request("10.0.2.2", 8888, true, "traffic-rollback")).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
    assert_eq!(device.proxy().as_deref(), Some("previous.proxy:7777"));
    assert!(!device.state().ca_mounted_globally);
    assert!(device.state().ca_namespace_pids.is_empty());
    assert!(device.scripted(|script| script.contains("umount '/system/etc/security/cacerts'")));
}

#[tokio::test]
async fn a_dropped_configure_rolls_proxy_and_uncommitted_ca_mounts_back() {
    let device = FakeDevice::new(33).with(|state| {
        state.proxy = Some("previous.proxy:7777".to_owned());
        state.zygote_pids = words(&["521"]);
        state.suspend_after_proxy_value = Some("10.0.2.2:9999".to_owned());
    });
    let coordinator = coordinator(&device);
    let task = spawn_configure(&coordinator, request("10.0.2.2", 9999, true, "traffic-cancel"));

    device.suspended.notified().await;
    abort(task).await;
    coordinator.settled(&device_id()).await;

    assert_eq!(device.proxy().as_deref(), Some("previous.proxy:7777"));
    assert!(!device.state().ca_mounted_globally);
    assert!(device.state().ca_namespace_pids.is_empty());
}

#[tokio::test]
async fn cancelled_callers_cannot_strand_the_transaction_queue() {
    let device = FakeDevice::new(33).with(|state| state.suspend_after_proxy_value = Some("10.0.2.2:9999".to_owned()));
    let coordinator = coordinator(&device);
    let holder = spawn_configure(&coordinator, request("10.0.2.2", 9999, false, "traffic-holder"));
    device.suspended.notified().await;

    let reserved = spawn_configure(&coordinator, request("10.0.2.2", 9999, false, "traffic-reserved"));
    wait_for_queue_depth(&coordinator, 1).await;
    let queued = spawn_configure(&coordinator, request("10.0.2.2", 9001, false, "traffic-queued"));
    wait_for_queue_depth(&coordinator, 2).await;
    let succeeding = spawn_configure(&coordinator, request("10.0.2.2", 9002, false, "traffic-success"));
    wait_for_queue_depth(&coordinator, 3).await;

    abort(queued).await;
    wait_for_queue_depth(&coordinator, 2).await;
    abort(holder).await;
    wait_for_queue_depth(&coordinator, 1).await;
    abort(reserved).await;

    assert_eq!(succeeding.await.unwrap().unwrap().proxy, "10.0.2.2:9002");
}

#[tokio::test]
async fn configure_never_restores_the_old_boots_proxy() {
    let device = FakeDevice::new(33).with(|state| {
        state.proxy = Some("previous.proxy:7777".to_owned());
        state.boot_identity = "boot-after-restart".to_owned();
    });

    let error = configure(&coordinator(&device), request("10.0.2.2", 9101, false, "traffic-boot")).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert_eq!(device.proxy().as_deref(), Some("10.0.2.2:9101"));
}

#[tokio::test]
async fn clear_never_restores_the_old_boots_proxy() {
    let device = FakeDevice::new(33);
    let coordinator = coordinator(&device);
    configure(&coordinator, local("traffic-boot-clear")).await.unwrap();
    device.state().boot_identity = "boot-after-restart".to_owned();

    let error = coordinator.clear(&instance(), owner(), confirmed()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert_eq!(device.proxy().as_deref(), Some(":0"));
}

#[tokio::test]
async fn configure_rolls_back_and_withholds_ownership_without_instance_confirmation() {
    let device = FakeDevice::new(33).with(|state| state.proxy = Some("previous.proxy:7777".to_owned()));
    let coordinator = coordinator(&device);

    let error =
        coordinator.configure(&instance(), owner(), &local("traffic-confirm-configure"), rejected()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert_eq!(device.proxy().as_deref(), Some("previous.proxy:7777"));
    let probe = coordinator
        .probe(&instance(), owner(), &probe_request("traffic-confirm-configure"), confirmed())
        .await
        .unwrap_err();
    assert_eq!(probe.code, TrailErrorCode::SessionStale);
}

#[tokio::test]
async fn clear_restores_the_proxy_and_keeps_ownership_without_instance_confirmation() {
    let device = FakeDevice::new(33);
    let coordinator = coordinator(&device);
    configure(&coordinator, local("traffic-confirm-clear")).await.unwrap();

    let error = coordinator.clear(&instance(), owner(), rejected()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert_eq!(device.proxy().as_deref(), Some("127.0.0.1:8888"));
    let retained =
        coordinator.probe(&instance(), owner(), &probe_request("traffic-confirm-clear"), confirmed()).await.unwrap();
    assert!(retained.verified);
    coordinator.clear(&instance(), owner(), confirmed()).await.unwrap();
    let repeated = coordinator.clear(&instance(), owner(), rejected()).await.unwrap_err();
    assert_eq!(repeated.code, TrailErrorCode::DeviceChanged);
}

#[tokio::test]
async fn probe_publishes_nothing_without_instance_confirmation() {
    let device = FakeDevice::new(33);
    let coordinator = coordinator(&device);
    configure(&coordinator, local("traffic-confirm-probe")).await.unwrap();

    let error =
        coordinator.probe(&instance(), owner(), &probe_request("traffic-confirm-probe"), rejected()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
}

#[tokio::test]
async fn clear_is_owner_fenced_and_idempotent_for_the_released_owner() {
    let device = FakeDevice::new(33).with(|state| state.zygote_pids = words(&["551"]));
    let coordinator = coordinator(&device);
    configure(&coordinator, request("127.0.0.1", 8888, true, "traffic-clear")).await.unwrap();

    coordinator.clear(&instance(), owner(), confirmed()).await.unwrap();

    assert_eq!(device.proxy().as_deref(), Some(":0"));
    // The CA is scoped to the boot: clear leaves the store mounted.
    assert!(device.state().ca_mounted_globally);
    assert!(device.state().ca_namespace_pids.contains("551"));
    assert!(!device.scripted(|script| script.contains(" -- umount ") || script.starts_with("umount ")));
    let count = device.state().commands.len();
    coordinator.clear(&instance(), owner(), confirmed()).await.unwrap();
    assert_eq!(device.state().commands.len(), count);

    // With no capture recorded any owner may clear what a vanished capture left in the guest.
    let stale = AndroidNetworkOwnerIdentity::new("stale", 1);
    coordinator.clear(&instance(), stale, confirmed()).await.unwrap();
    assert_eq!(device.proxy().as_deref(), Some(":0"));
}

#[tokio::test]
async fn a_newer_generation_replaces_the_owner_while_stale_and_conflicting_claims_fail() {
    let device = FakeDevice::new(33);
    let coordinator = coordinator(&device);
    configure(&coordinator, local("traffic-owner-one")).await.unwrap();

    let older = AndroidNetworkOwnerIdentity::new("older", 0);
    let stale = coordinator.configure(&instance(), older, &local("traffic-owner-old"), confirmed()).await.unwrap_err();
    assert_eq!(stale.code, TrailErrorCode::SessionStale);

    let conflicting = AndroidNetworkOwnerIdentity::new("conflict", 1);
    let conflict = coordinator
        .configure(&instance(), conflicting, &local("traffic-owner-conflict"), confirmed())
        .await
        .unwrap_err();
    assert_eq!(conflict.code, TrailErrorCode::ClaimConflict);

    let newer = AndroidNetworkOwnerIdentity::new("newer", 2);
    let replacement = request("127.0.0.1", 9090, false, "traffic-owner-new");
    let result = coordinator.configure(&instance(), newer, &replacement, confirmed()).await.unwrap();
    assert_eq!(result.proxy, "127.0.0.1:9090");
}

#[tokio::test]
async fn probe_proves_proxy_process_ca_namespace_traffic_and_boot() {
    let device = FakeDevice::new(34).with(|state| {
        state.zygote_pids = words(&["601"]);
        state.application_pids = words(&["701"]);
    });
    let coordinator = coordinator(&device);
    configure(&coordinator, request("127.0.0.1", 8888, true, "traffic-probe")).await.unwrap();
    let asked = probe_request("traffic-probe");

    let verified = coordinator.probe(&instance(), owner(), &asked, confirmed()).await.unwrap();
    assert!(verified.verified);
    assert_eq!(verified.traffic_id.as_deref(), Some("traffic-probe"));
    assert_eq!(verified.process_id, Some(701));

    let other = probe_request("traffic-other");
    let mismatch = coordinator.probe(&instance(), owner(), &other, confirmed()).await.unwrap();
    assert!(!mismatch.verified);
    assert_eq!(mismatch.reason.as_deref(), Some("network-traffic-mismatch"));

    let changed = AndroidRunningInstance::new(device_id(), "emulator-5554", "boot-network-changed");
    let rebooted = coordinator.probe(&changed, owner(), &asked, confirmed()).await.unwrap();
    assert!(!rebooted.verified);
    assert_eq!(rebooted.reason.as_deref(), Some("device-boot-changed"));

    device.state().proxy = Some("other.proxy:1234".to_owned());
    let replaced = coordinator.probe(&instance(), owner(), &asked, confirmed()).await.unwrap();
    assert!(!replaced.verified);
    assert_eq!(replaced.reason.as_deref(), Some("android-global-proxy-mismatch"));
}

#[tokio::test]
async fn probe_does_not_accept_a_global_ca_without_a_zygote_namespace() {
    let device = FakeDevice::new(33).with(|state| state.zygote_pids = words(&["611"]));
    let coordinator = coordinator(&device);
    configure(&coordinator, request("127.0.0.1", 8888, true, "traffic-zygote")).await.unwrap();
    device.state().zygote_pids.clear();

    let result = coordinator.probe(&instance(), owner(), &probe_request("traffic-zygote"), confirmed()).await.unwrap();

    assert!(!result.verified);
    assert_eq!(result.reason.as_deref(), Some("android-certificate-authority-unavailable"));
}

#[tokio::test]
async fn probe_keeps_the_typed_transport_error() {
    let device = FakeDevice::new(33);
    let coordinator = coordinator(&device);
    configure(&coordinator, local("traffic-transport")).await.unwrap();
    device.state().fail_once_containing = Some("settings get global http_proxy".to_owned());

    let error =
        coordinator.probe(&instance(), owner(), &probe_request("traffic-transport"), confirmed()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
}

struct NoControlEndpoint;

impl AndroidCameraEmulatorLocating for NoControlEndpoint {
    fn target(&self, context: &ToolSessionContext) -> TrailResult<AndroidCameraEmulatorTarget> {
        Err(crate::emulator_control_unavailable(context.device_id().as_str()))
    }
}

fn provider(tools: Result<HostToolResolution, HostToolResolutionError>) -> AndroidEmulatorToolsProvider {
    let directory = std::env::temp_dir().join("trail-network-tools-tests");
    AndroidEmulatorPlatform::with_resolution(
        AndroidEmulatorConfiguration::new(&directory, &directory, &directory),
        tools,
        FakeDevice::new(33),
        Arc::new(NoControlEndpoint),
    )
}

#[test]
fn the_catalog_says_so_when_host_tooling_is_absent() {
    let error = HostToolResolutionError {
        kind: ResolutionErrorKind::ToolNotFound,
        tool: HostTool::Adb,
        message: "adb was not found.".to_owned(),
        search_attempts: Vec::new(),
    };

    let capability = provider(Err(error)).network_capability();

    assert_eq!(capability.status, ToolCapabilityStatus::Unavailable);
    let operations: Vec<_> =
        capability.operations.iter().map(|operation| (operation.id.as_str(), operation.status)).collect();
    let unavailable = ToolCapabilityStatus::Unavailable;
    assert_eq!(operations, [("clear", unavailable), ("configure", unavailable), ("probe", unavailable)]);
    assert_eq!(capability.diagnostic.unwrap().code, "android_host_tool_not_found");
}

#[test]
fn the_catalog_documents_conditional_and_boot_scoped_ca_support() {
    let tool = |tool, path: &str| ResolvedHostTool {
        tool,
        executable_path: path.into(),
        source: HostToolSource::ExplicitOverride,
        search_attempts: Vec::new(),
    };
    let tools = HostToolResolution {
        adb: tool(HostTool::Adb, "/sdk/platform-tools/adb"),
        emulator: tool(HostTool::Emulator, "/sdk/emulator/emulator"),
    };

    let capability = provider(Ok(tools)).network_capability();

    assert_eq!(capability.status, ToolCapabilityStatus::Degraded);
    let operations: Vec<_> = capability
        .operations
        .iter()
        .map(|operation| {
            let code = operation.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str());
            (operation.id.as_str(), operation.status, code)
        })
        .collect();
    assert_eq!(
        operations,
        [
            ("clear", ToolCapabilityStatus::Ready, None),
            ("configure", ToolCapabilityStatus::Degraded, Some("android_network_ca_support_conditional")),
            ("probe", ToolCapabilityStatus::Ready, None),
        ]
    );
    let diagnostic = capability.diagnostic.unwrap();
    assert_eq!(diagnostic.code, "android_network_ca_boot_scoped");
    assert!(diagnostic.fields.iter().any(|field| field.key == "lifecycle" && field.value == "emulator-boot"));
}
