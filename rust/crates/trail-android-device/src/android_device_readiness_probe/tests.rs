use std::collections::{BTreeSet, HashMap};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use futures_util::FutureExt as _;
use time::OffsetDateTime;
use trail_android::adb::{
    AdbConnectOutcome, AdbDisconnectOutcome, AdbHostAddress, AdbMdnsService, AdbPairOutcome, AdbPairingSecret,
};
use trail_android::command::{CommandError, CommandResult};

use super::*;
use crate::AndroidDeviceIdentity;
use crate::test_support::*;

const ADB: &str = "/sdk/platform-tools/adb";

struct ServerShape(Option<usize>);

#[async_trait]
impl AdbServerVersionReading for ServerShape {
    async fn server_version(&self) -> Result<usize, AdbServerError> {
        self.0.ok_or(AdbServerError::ServerUnavailable { port: 5037 })
    }
}

/// A server that answers only after `start-server` ran, like adb's own client.
struct StartableServer {
    started: Arc<AtomicBool>,
    version: usize,
}

#[async_trait]
impl AdbServerVersionReading for StartableServer {
    async fn server_version(&self) -> Result<usize, AdbServerError> {
        if self.started.load(Ordering::SeqCst) {
            Ok(self.version)
        } else {
            Err(AdbServerError::ServerUnavailable { port: 5037 })
        }
    }
}

fn banner(protocol_version: usize) -> String {
    format!(
        "Android Debug Bridge version 1.0.{protocol_version}\nVersion 37.0.1-14910828\n\
         Installed as {ADB}\nRunning on Darwin 27.2.0 (arm64)\n"
    )
}

struct AdbExecutor {
    calls: Mutex<Vec<Vec<String>>>,
    version_output: String,
    /// Set by a `start-server`.
    started: Arc<AtomicBool>,
}

impl AdbExecutor {
    fn new() -> Arc<Self> {
        Self::printing(&banner(41))
    }

    fn printing(version_output: &str) -> Arc<Self> {
        Arc::new(Self { calls: Mutex::default(), version_output: version_output.to_owned(), started: Arc::default() })
    }

    fn calls(&self) -> Vec<Vec<String>> {
        lock(&self.calls).clone()
    }
}

impl CommandRunner for AdbExecutor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        lock(&self.calls).push(command.arguments.clone());
        if command.arguments == ["start-server"] {
            self.started.store(true, Ordering::SeqCst);
        }
        let output = if command.arguments == ["version"] { self.version_output.clone() } else { String::new() };
        Ok(exited(0, output, ""))
    }
}

fn checks_with(
    server: impl AdbServerVersionReading + 'static,
    executor: Arc<AdbExecutor>,
    adb_path: Option<&str>,
    claim: impl Fn() -> bool + Send + Sync + 'static,
) -> AndroidHostReadinessChecks {
    AndroidHostReadinessChecks {
        adb_path: adb_path.map(PathBuf::from),
        server_reader: Arc::new(server),
        executor,
        claim_server_start: Arc::new(claim),
        mdns: None,
        local_network: None,
        record_server_start: None,
        adb_server_starter: None,
    }
}

fn host_checks(server: impl AdbServerVersionReading + 'static, executor: Arc<AdbExecutor>) -> AndroidHostReadinessChecks {
    checks_with(server, executor, Some(ADB), || true)
}

fn codes(checks: &[ReadinessCheck]) -> Vec<&str> {
    checks.iter().map(|check| check.code.as_str()).collect()
}

fn check<'a>(code: &str, checks: &'a [ReadinessCheck]) -> Option<&'a ReadinessCheck> {
    checks.iter().find(|check| check.code == code)
}

fn status(code: &str, checks: &[ReadinessCheck]) -> Option<ReadinessCheckStatus> {
    check(code, checks).map(|check| check.status)
}

fn diagnostic_code<'a>(code: &str, checks: &'a [ReadinessCheck]) -> Option<&'a str> {
    Some(check(code, checks)?.diagnostic.as_ref()?.code.as_str())
}

fn fields(check: Option<&ReadinessCheck>) -> Vec<DiagnosticField> {
    check.and_then(|check| check.diagnostic.as_ref()).map(|diagnostic| diagnostic.fields.clone()).unwrap_or_default()
}

fn field_map(check: Option<&ReadinessCheck>) -> HashMap<String, String> {
    fields(check).into_iter().map(|field| (field.key, field.value)).collect()
}

fn message(check: Option<&ReadinessCheck>) -> Option<&str> {
    Some(check?.diagnostic.as_ref()?.message.as_str())
}

#[tokio::test]
async fn a_running_server_with_the_matching_adb_passes_both_checks_and_names_the_toolchain() {
    let executor = AdbExecutor::new();
    let outcome = host_checks(ServerShape(Some(41)), executor.clone()).run().await.expect("checked");

    assert!(outcome.server_reachable);
    assert_eq!(codes(&outcome.host_checks), ["adb_server", "adb_client_match"]);
    assert!(outcome.host_checks.iter().all(|check| check.status == ReadinessCheckStatus::Passed));
    assert_eq!(fields(outcome.host_checks.first()), [DiagnosticField::new("serverVersion", "41")]);
    let mut toolchain = HostToolchainEvidence::new("android_sdk", ADB, "37.0.1");
    toolchain.build = Some("14910828".to_owned());
    assert_eq!(outcome.toolchain, Some(toolchain));
    assert_eq!(executor.calls(), [["version"]]);
}

#[tokio::test]
async fn a_server_of_another_adb_version_is_an_attention_with_both_versions() {
    let outcome = host_checks(ServerShape(Some(40)), AdbExecutor::new()).run().await.expect("checked");

    assert!(outcome.server_reachable);
    assert_eq!(status("adb_client_match", &outcome.host_checks), Some(ReadinessCheckStatus::Attention));
    assert_eq!(diagnostic_code("adb_client_match", &outcome.host_checks), Some("adb_server_version_mismatch"));
    assert_eq!(
        fields(check("adb_client_match", &outcome.host_checks)),
        [DiagnosticField::new("serverVersion", "40"), DiagnosticField::new("clientVersion", "41")]
    );
}

#[tokio::test]
async fn a_silent_server_is_blocked_after_one_start_server_and_the_probe_never_starts_it_twice() {
    let executor = AdbExecutor::new();
    let claimed = Arc::new(AtomicBool::new(false));
    let probe = || {
        let claimed = claimed.clone();
        checks_with(ServerShape(None), executor.clone(), Some(ADB), move || !claimed.swap(true, Ordering::SeqCst))
    };

    let first = probe().run().await.expect("checked");
    let second = probe().run().await.expect("checked");

    assert!(!first.server_reachable);
    assert_eq!(codes(&first.host_checks), ["adb_server"]);
    assert_eq!(status("adb_server", &first.host_checks), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(first.server_diagnostic().map(|diagnostic| diagnostic.code.as_str()), Some("adb_server_unavailable"));
    assert!(!second.server_reachable);
    assert_eq!(executor.calls().iter().filter(|call| *call == &["start-server"]).count(), 1);
}

#[tokio::test]
async fn when_start_server_brings_the_server_up_the_checks_pass() {
    let executor = AdbExecutor::new();
    let server = StartableServer { started: executor.started.clone(), version: 41 };
    let outcome = host_checks(server, executor.clone()).run().await.expect("checked");

    assert!(outcome.server_reachable);
    assert_eq!(outcome.host_checks[0].status, ReadinessCheckStatus::Passed);
    assert_eq!(executor.calls()[0], ["start-server"]);
}

#[tokio::test]
async fn a_reachable_server_is_never_asked_to_start() {
    let executor = AdbExecutor::new();
    let checks = checks_with(ServerShape(Some(41)), executor.clone(), Some(ADB), || {
        panic!("start-server must not be claimed while the server answers")
    });
    checks.run().await.expect("checked");
    assert!(!executor.calls().iter().any(|call| call == &["start-server"]));
}

#[tokio::test]
async fn without_a_resolved_adb_the_server_is_read_by_socket_alone_and_the_client_match_is_unknown() {
    let executor = AdbExecutor::new();
    let outcome =
        checks_with(ServerShape(Some(41)), executor.clone(), None, || true).run().await.expect("checked");

    assert_eq!(status("adb_client_match", &outcome.host_checks), Some(ReadinessCheckStatus::Unknown));
    assert_eq!(diagnostic_code("adb_client_match", &outcome.host_checks), Some("adb_client_unresolved"));
    assert_eq!(outcome.toolchain, None);
    assert!(executor.calls().is_empty());
}

#[tokio::test]
async fn an_adb_version_that_cannot_be_read_is_unknown_not_a_mismatch() {
    let outcome =
        host_checks(ServerShape(Some(41)), AdbExecutor::printing("garbage\n")).run().await.expect("checked");

    assert_eq!(status("adb_client_match", &outcome.host_checks), Some(ReadinessCheckStatus::Unknown));
    assert_eq!(diagnostic_code("adb_client_match", &outcome.host_checks), Some("adb_client_unreadable"));
    assert_eq!(outcome.toolchain, None);
}

#[test]
fn adb_version_output_parses_into_protocol_version_and_platform_tools_version() {
    assert_eq!(
        AndroidADBClientVersion::parse(&banner(41)),
        Some(AndroidADBClientVersion {
            protocol_version: 41,
            tools_version: Some("37.0.1".to_owned()),
            tools_build: Some("14910828".to_owned()),
        })
    );
    let bare = AndroidADBClientVersion::parse("Android Debug Bridge version 1.0.39\n").expect("a banner");
    assert_eq!(bare.tools_version, None);
    assert_eq!(AndroidADBClientVersion::parse(""), None);
}

// Per-device checks

fn usable_moto_with_sdk(sdk_level: i64) -> AndroidPhysicalDeviceObservation {
    let identity = AndroidDeviceIdentity { sdk_level: Some(sdk_level), ..moto() };
    observe("TESTSERIAL01 device usb:1245184X model:moto_g54_5G transport_id:55", &[(SERIAL, identity)])
}

fn usable_moto() -> AndroidPhysicalDeviceObservation {
    usable_moto_with_sdk(35)
}

/// What the script prints; the default is a healthy, unlocked phone with the Runner installed and
/// Stay awake on.
struct ShellOutput {
    input: &'static str,
    package: &'static str,
    verifier: &'static str,
    stay: &'static str,
    keyguard_showing: bool,
}

impl Default for ShellOutput {
    fn default() -> Self {
        Self { input: "0", package: "0", verifier: "0", stay: "7", keyguard_showing: false }
    }
}

impl ShellOutput {
    fn text(&self) -> String {
        format!(
            "{}{}\n{}{}\n{}{}\n{}{}\n{}\n  isKeyguardShowing={}\n  Local User 0 (current): deviceLocked={}\n{}\n  \
             mWakefulness=Awake\n",
            AndroidDeviceReadinessChecks::INPUT_MARKER,
            self.input,
            AndroidDeviceReadinessChecks::PACKAGE_MARKER,
            self.package,
            AndroidDeviceReadinessChecks::VERIFIER_MARKER,
            self.verifier,
            AndroidDeviceReadinessChecks::STAY_AWAKE_MARKER,
            self.stay,
            AndroidDeviceReadinessChecks::KEYGUARD_MARKER,
            self.keyguard_showing,
            i32::from(self.keyguard_showing),
            AndroidKeyguardObservation::SCREEN_MARKER,
        )
    }
}

fn device_checks(output: ShellOutput) -> Vec<ReadinessCheck> {
    AndroidDeviceReadinessChecks::checks(&usable_moto(), Some(&output.text()), true).expect("checked")
}

#[test]
fn a_healthy_phone_passes_every_check_in_order() {
    let checks = device_checks(ShellOutput::default());
    assert_eq!(
        codes(&checks),
        ["adb_authorization", "os_version", "input_injection", "runner_installed", "screen_lock", "stay_awake"]
    );
    assert!(checks.iter().all(|check| check.status == ReadinessCheckStatus::Passed));
    assert_eq!(
        fields(check("runner_installed", &checks)),
        [DiagnosticField::new("removeCommand", "adb uninstall app.vivaz.trail.runner")]
    );
}

#[test]
fn input_keyevent_with_a_non_zero_exit_code_is_the_manufacturer_gate() {
    let checks = device_checks(ShellOutput { input: "255", ..ShellOutput::default() });
    assert_eq!(status("input_injection", &checks), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(diagnostic_code("input_injection", &checks), Some("blocked_by_oem"));
    assert!(fields(check("input_injection", &checks)).contains(&DiagnosticField::new("gate", "input_injection")));
}

#[test]
fn a_missing_runner_with_install_verification_on_is_two_attentions_and_off_passes() {
    let missing = |verifier| device_checks(ShellOutput { package: "1", verifier, ..ShellOutput::default() });
    let verified = missing("1");
    assert_eq!(status("runner_installed", &verified), Some(ReadinessCheckStatus::Attention));
    assert_eq!(diagnostic_code("runner_installed", &verified), Some("runner_not_installed"));
    assert_eq!(status("install_verification", &verified), Some(ReadinessCheckStatus::Attention));
    assert_eq!(diagnostic_code("install_verification", &verified), Some("adb_install_verification_on"));
    assert_eq!(status("install_verification", &missing("null")), Some(ReadinessCheckStatus::Attention));
    assert_eq!(status("install_verification", &missing("0")), Some(ReadinessCheckStatus::Passed));
}

#[test]
fn install_verification_is_not_asked_while_the_runner_is_installed() {
    let checks = device_checks(ShellOutput { verifier: "1", ..ShellOutput::default() });
    assert_eq!(check("install_verification", &checks), None);
}

#[test]
fn a_locked_phone_is_an_attention_that_says_it_needs_the_unlock() {
    let checks = device_checks(ShellOutput { keyguard_showing: true, ..ShellOutput::default() });
    assert_eq!(status("screen_lock", &checks), Some(ReadinessCheckStatus::Attention));
    assert_eq!(diagnostic_code("screen_lock", &checks), Some("requires_unlock"));
}

#[test]
fn stay_awake_off_is_an_attention_and_any_power_source_bit_passes() {
    let off = device_checks(ShellOutput { stay: "0", ..ShellOutput::default() });
    assert_eq!(status("stay_awake", &off), Some(ReadinessCheckStatus::Attention));
    assert_eq!(diagnostic_code("stay_awake", &off), Some("stay_awake_off"));
    let usb = device_checks(ShellOutput { stay: "2", ..ShellOutput::default() });
    assert_eq!(status("stay_awake", &usb), Some(ReadinessCheckStatus::Passed));
}

#[test]
fn truncated_output_leaves_the_unread_checks_unknown_never_passed() {
    let output = format!("{}0\n", AndroidDeviceReadinessChecks::INPUT_MARKER);
    let checks = AndroidDeviceReadinessChecks::checks(&usable_moto(), Some(&output), true).expect("checked");
    assert_eq!(status("input_injection", &checks), Some(ReadinessCheckStatus::Passed));
    for code in ["runner_installed", "screen_lock", "stay_awake"] {
        assert_eq!(status(code, &checks), Some(ReadinessCheckStatus::Unknown), "{code}");
    }
    assert_eq!(diagnostic_code("stay_awake", &checks), Some("adb_shell_output_unreadable"));
}

#[test]
fn a_shell_that_did_not_answer_leaves_the_shell_checks_unknown_and_the_rest_read() {
    let checks = AndroidDeviceReadinessChecks::checks(&usable_moto(), None, true).expect("checked");
    assert_eq!(status("adb_authorization", &checks), Some(ReadinessCheckStatus::Passed));
    assert_eq!(status("os_version", &checks), Some(ReadinessCheckStatus::Passed));
    for code in ["input_injection", "runner_installed", "screen_lock", "stay_awake"] {
        assert_eq!(status(code, &checks), Some(ReadinessCheckStatus::Unknown), "{code}");
        assert_eq!(diagnostic_code(code, &checks), Some("adb_shell_unavailable"), "{code}");
    }
}

#[test]
fn an_android_older_than_the_runner_is_blocked_with_the_levels() {
    let output = ShellOutput::default().text();
    let checks = AndroidDeviceReadinessChecks::checks(&usable_moto_with_sdk(25), Some(&output), true).expect("ok");
    assert_eq!(status("os_version", &checks), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(diagnostic_code("os_version", &checks), Some("os_version_unsupported"));
    assert_eq!(
        fields(check("os_version", &checks)),
        [DiagnosticField::new("sdkLevel", "25"), DiagnosticField::new("minimumSdkLevel", "26")]
    );
}

#[test]
fn an_unauthorized_phone_is_blocked_as_untrusted_and_gets_no_shell_checks() {
    let observation = observe("TESTSERIAL01 unauthorized usb:1245184X transport_id:44", &[]);
    let checks = AndroidDeviceReadinessChecks::checks(&observation, None, true).expect("checked");
    assert_eq!(codes(&checks), ["adb_authorization"]);
    assert_eq!(status("adb_authorization", &checks), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(diagnostic_code("adb_authorization", &checks), Some("device_untrusted"));
    assert_eq!(fields(checks.first()), [DiagnosticField::new("adbState", "unauthorized")]);
}

#[test]
fn no_permissions_on_the_usb_node_is_untrusted_with_its_own_adb_state() {
    let observation = observe(
        "TESTSERIAL01 no permissions (user in plugdev group; are your udev rules wrong?); see \
         [https://developer.android.com/studio/run/device.html#setting-up] usb:1245184X transport_id:44",
        &[],
    );
    let checks = AndroidDeviceReadinessChecks::checks(&observation, None, true).expect("checked");
    assert_eq!(diagnostic_code("adb_authorization", &checks), Some("device_untrusted"));
    assert_eq!(fields(checks.first()), [DiagnosticField::new("adbState", "no_permissions")]);
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Call {
    adb_serial: String,
    command: String,
    timeout: Duration,
}

struct ShellStub {
    calls: Mutex<Vec<Call>>,
    reply: fn(&str) -> Result<String, AdbServerError>,
}

impl ShellStub {
    fn new(reply: fn(&str) -> Result<String, AdbServerError>) -> Arc<Self> {
        Arc::new(Self { calls: Mutex::default(), reply })
    }

    fn healthy() -> Arc<Self> {
        Self::new(|_| Ok(ShellOutput::default().text()))
    }

    fn calls(&self) -> Vec<Call> {
        lock(&self.calls).clone()
    }
}

#[async_trait]
impl AndroidDeviceShellRunning for ShellStub {
    async fn run(&self, adb_serial: &str, command: &str, timeout: Duration) -> Result<String, AdbServerError> {
        lock(&self.calls).push(Call { adb_serial: adb_serial.to_owned(), command: command.to_owned(), timeout });
        (self.reply)(adb_serial)
    }
}

async fn readiness(
    stub: &Arc<ShellStub>,
    may_probe: bool,
    observations: &[AndroidPhysicalDeviceObservation],
) -> Vec<PhysicalDeviceReadiness> {
    AndroidDeviceReadinessChecks::new(stub.clone(), Arc::new(move |_| may_probe)).run(observations).await
}

#[tokio::test]
async fn the_runner_reads_each_usable_device_once_on_its_active_serial_with_the_3_s_deadline() {
    let stub = ShellStub::healthy();
    let devices = readiness(&stub, true, &[usable_moto()]).await;

    assert_eq!(
        stub.calls(),
        [Call {
            adb_serial: SERIAL.to_owned(),
            command: AndroidDeviceReadinessChecks::script(true),
            timeout: Duration::from_secs(3),
        }]
    );
    assert_eq!(devices.len(), 1);
    assert_eq!(devices[0].name, "moto g54 5G");
    assert_eq!(devices[0].device_id.as_str(), "android-device:TESTSERIAL01");
    assert!(devices[0].checks.iter().all(|check| check.status == ReadinessCheckStatus::Passed));
}

#[tokio::test]
async fn a_device_this_trail_does_not_own_gets_no_input_probe() {
    let stub = ShellStub::healthy();
    let devices = readiness(&stub, false, &[usable_moto()]).await;

    let command = stub.calls()[0].command.clone();
    assert_eq!(command, AndroidDeviceReadinessChecks::script(false));
    assert!(!command.contains("input keyevent"));
    let checks = &devices[0].checks;
    assert_eq!(status("input_injection", checks), Some(ReadinessCheckStatus::Unknown));
    assert_eq!(diagnostic_code("input_injection", checks), Some("device_not_owned"));
    assert_eq!(status("runner_installed", checks), Some(ReadinessCheckStatus::Passed));
}

#[tokio::test]
async fn a_shell_that_fails_leaves_that_devices_shell_checks_unknown() {
    let stub = ShellStub::new(|_| Err(AdbServerError::ServerUnavailable { port: 5037 }));
    let devices = readiness(&stub, true, &[usable_moto()]).await;
    let checks = &devices[0].checks;
    assert_eq!(status("adb_authorization", checks), Some(ReadinessCheckStatus::Passed));
    assert_eq!(status("input_injection", checks), Some(ReadinessCheckStatus::Unknown));
}

#[tokio::test]
async fn two_devices_are_read_each_on_its_own_route_and_keep_their_order() {
    let second = AndroidDeviceIdentity {
        serial_number: "TESTSERIAL02".to_owned(),
        manufacturer: "samsung".to_owned(),
        model: "SM-S921B".to_owned(),
        release_version: "14".to_owned(),
        sdk_level: Some(34),
        ..AndroidDeviceIdentity::default()
    };
    let observed = observations(
        "TESTSERIAL02 device usb:2 model:SM_S921B transport_id:2\n\
         TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:1",
        &[(SERIAL, moto()), ("TESTSERIAL02", second)],
    );
    assert_eq!(observed.len(), 2);
    // The second one's vendor gate: only it fails the input probe.
    let stub = ShellStub::new(|serial| {
        let input = if serial == "TESTSERIAL02" { "255" } else { "0" };
        Ok(ShellOutput { input, ..ShellOutput::default() }.text())
    });
    let devices = readiness(&stub, true, &observed).await;

    assert_eq!(
        devices.iter().map(|device| &device.device_id).collect::<Vec<_>>(),
        observed.iter().map(|observation| &observation.device_id).collect::<Vec<_>>()
    );
    let called: BTreeSet<String> = stub.calls().into_iter().map(|call| call.adb_serial).collect();
    assert_eq!(called, BTreeSet::from([SERIAL.to_owned(), "TESTSERIAL02".to_owned()]));
    for device in devices {
        let blocked = status("input_injection", &device.checks) == Some(ReadinessCheckStatus::Blocked);
        assert_eq!(blocked, device.device_id.as_str() == "android-device:TESTSERIAL02");
    }
}

#[test]
fn the_device_script_is_one_script_with_every_marker_and_the_keyguard_probe() {
    let script = AndroidDeviceReadinessChecks::script(true);
    let package = format!("pm path {} app.vivaz.trail.runner", AndroidDeviceUser::DEVICE_SCRIPT_FLAG);
    for marker in [
        "input keyevent 0",
        "@@trail-rc-input=",
        package.as_str(),
        "@@trail-rc-pm=",
        "verifier_verify_adb_installs",
        "stay_on_while_plugged_in",
        "@@trail-keyguard:begin",
        AndroidKeyguardObservation::SHELL_SCRIPT,
    ] {
        assert!(script.contains(marker), "{marker}");
    }
}

// Host readiness: adb mDNS

struct MdnsReader(Result<bool, AdbServerError>);

#[async_trait]
impl AdbPairingControlling for MdnsReader {
    async fn pair(&self, _: &AdbHostAddress, _: &AdbPairingSecret) -> Result<AdbPairOutcome, AdbServerError> {
        Err(unused())
    }

    async fn connect(&self, _: &AdbHostAddress) -> Result<AdbConnectOutcome, AdbServerError> {
        Err(unused())
    }

    async fn disconnect_target(&self, _: &str) -> Result<AdbDisconnectOutcome, AdbServerError> {
        Err(unused())
    }

    async fn is_mdns_running(&self) -> Result<bool, AdbServerError> {
        self.0.clone()
    }

    async fn mdns_services(&self) -> Result<Vec<AdbMdnsService>, AdbServerError> {
        Ok(Vec::new())
    }
}

fn unused() -> AdbServerError {
    AdbServerError::ProtocolViolation { detail: "unused".to_owned() }
}

#[tokio::test]
async fn a_server_with_mdns_passes_adb_mdns() {
    let check = AndroidHostReadinessChecks::mdns_check(&MdnsReader(Ok(true))).await.expect("checked");
    assert_eq!(check.code, "adb_mdns");
    assert_eq!(check.status, ReadinessCheckStatus::Passed);
}

#[tokio::test]
async fn a_server_without_mdns_is_an_attention() {
    let check = AndroidHostReadinessChecks::mdns_check(&MdnsReader(Ok(false))).await.expect("checked");
    assert_eq!(check.status, ReadinessCheckStatus::Attention);
    assert_eq!(check.diagnostic.expect("a diagnostic").code, "adb_mdns_unavailable");
}

#[tokio::test]
async fn an_mdns_state_that_cannot_be_read_is_unknown_never_a_guess() {
    let reader = MdnsReader(Err(AdbServerError::TimedOut { service: "host:mdns:check".to_owned() }));
    let check = AndroidHostReadinessChecks::mdns_check(&reader).await.expect("checked");
    assert_eq!(check.status, ReadinessCheckStatus::Unknown);
    assert_eq!(check.diagnostic.expect("a diagnostic").code, "adb_mdns_unreadable");
}

fn quiet_host() -> AndroidHostReadinessChecks {
    checks_with(ServerShape(Some(41)), AdbExecutor::printing(""), None, || false)
}

#[tokio::test]
async fn the_host_checks_add_adb_mdns_after_the_client_match_when_a_reader_is_given() {
    let mut checks = quiet_host();
    checks.mdns = Some(Arc::new(MdnsReader(Ok(true))));
    let outcome = checks.run().await.expect("checked");
    assert_eq!(codes(&outcome.host_checks), ["adb_server", "adb_client_match", "adb_mdns"]);
}

// Host readiness: Local Network

fn seen() -> OffsetDateTime {
    OffsetDateTime::from_unix_timestamp(1_800_000_000).expect("a date")
}

async fn with_evidence(evidence: AndroidLocalNetworkEvidence) -> Vec<ReadinessCheck> {
    let mut checks = quiet_host();
    checks.local_network = Some(Arc::new(move || evidence));
    checks.run().await.expect("checked").host_checks
}

#[tokio::test]
async fn a_live_network_route_passes_adb_local_network() {
    let checks = with_evidence(AndroidLocalNetworkEvidence::Reachable).await;
    assert_eq!(status("adb_local_network", &checks), Some(ReadinessCheckStatus::Passed));
}

#[tokio::test]
async fn a_recorded_no_route_to_host_blocks_adb_local_network_with_when_it_was_seen() {
    let checks = with_evidence(AndroidLocalNetworkEvidence::Denied(seen())).await;
    assert_eq!(status("adb_local_network", &checks), Some(ReadinessCheckStatus::Blocked));
    assert_eq!(diagnostic_code("adb_local_network", &checks), Some("adb_local_network_denied"));
    let denied = check("adb_local_network", &checks);
    assert!(message(denied).is_some_and(|message| message.contains("Local Network")));
    assert_eq!(field_map(denied).get("observedAt").map(String::as_str), Some("2027-01-15T08:00:00Z"));
}

#[tokio::test]
async fn without_evidence_the_local_network_check_is_not_listed() {
    let checks = with_evidence(AndroidLocalNetworkEvidence::None).await;
    assert_eq!(check("adb_local_network", &checks), None);
}

// Host readiness: who started the adb server

fn denied_check(starter: Option<AndroidADBServerStarter>) -> ReadinessCheck {
    AndroidHostReadinessChecks::local_network_check(AndroidLocalNetworkEvidence::Denied(seen()), starter)
        .expect("checked")
        .expect("listed")
}

#[test]
fn a_denial_by_a_server_another_program_started_offers_the_fix_and_names_that_program() {
    for starter in
        [AndroidADBServerStarter::OtherProgram, AndroidADBServerStarter::OtherTrail, AndroidADBServerStarter::TrailGone]
    {
        let check = denied_check(Some(starter));
        assert_eq!(check.status, ReadinessCheckStatus::Blocked);
        assert_eq!(field_map(Some(&check)).get("adbServerStarter").map(String::as_str), Some(starter.as_str()));
        assert_eq!(field_map(Some(&check)).get("fix").map(String::as_str), Some("adb-server"));
        assert_eq!(message(Some(&check)), Some(AndroidHostReadinessChecks::OTHER_PROGRAM_SERVER_MESSAGE));
    }
}

#[test]
fn a_denial_of_trails_own_server_offers_no_fix() {
    let check = denied_check(Some(AndroidADBServerStarter::ThisTrail));
    assert_eq!(field_map(Some(&check)).get("adbServerStarter").map(String::as_str), Some("this_trail"));
    assert_eq!(field_map(Some(&check)).get("fix"), None);
    assert_eq!(message(Some(&check)), Some(AndroidHostReadinessChecks::TRAIL_LOST_ACCESS_MESSAGE));
}

#[test]
fn without_a_starter_the_denial_keeps_the_plain_message_and_no_fix() {
    let check = denied_check(None);
    assert_eq!(field_map(Some(&check)).get("adbServerStarter"), None);
    assert_eq!(field_map(Some(&check)).get("fix"), None);
}

#[tokio::test]
async fn run_asks_for_the_starter_only_on_a_denial() {
    let asked = Arc::new(AtomicUsize::new(0));
    let mut host = host_checks(ServerShape(Some(41)), AdbExecutor::new());
    let counted = asked.clone();
    host.adb_server_starter = Some(Arc::new(move || {
        counted.fetch_add(1, Ordering::SeqCst);
        async { AndroidADBServerStarter::OtherProgram }.boxed()
    }));

    host.local_network = Some(Arc::new(|| AndroidLocalNetworkEvidence::Reachable));
    host.run().await.expect("checked");
    assert_eq!(asked.load(Ordering::SeqCst), 0);

    let evidence = AndroidLocalNetworkEvidence::Denied(seen());
    host.local_network = Some(Arc::new(move || evidence));
    let outcome = host.run().await.expect("checked");
    assert_eq!(asked.load(Ordering::SeqCst), 1);
    let denied = check(AndroidHostReadinessChecks::LOCAL_NETWORK_CODE, &outcome.host_checks);
    assert_eq!(field_map(denied).get("fix").map(String::as_str), Some("adb-server"));
}

#[tokio::test]
async fn the_start_is_recorded_only_after_trails_own_start_server_brought_the_server_up() {
    let recorded = Arc::new(AtomicUsize::new(0));
    let record = |host: &mut AndroidHostReadinessChecks| {
        let recorded = recorded.clone();
        host.record_server_start = Some(Arc::new(move |_| {
            recorded.fetch_add(1, Ordering::SeqCst);
            async {}.boxed()
        }));
    };

    // Server answers on its own: Trail did not start it.
    let mut host = host_checks(ServerShape(Some(41)), AdbExecutor::new());
    record(&mut host);
    host.run().await.expect("checked");
    assert_eq!(recorded.load(Ordering::SeqCst), 0);

    // Server stays down after start-server: nothing to record.
    host = host_checks(ServerShape(None), AdbExecutor::new());
    record(&mut host);
    host.run().await.expect("checked");
    assert_eq!(recorded.load(Ordering::SeqCst), 0);

    // start-server brings it up: recorded once.
    let executor = AdbExecutor::new();
    host = host_checks(StartableServer { started: executor.started.clone(), version: 41 }, executor);
    record(&mut host);
    host.run().await.expect("checked");
    assert_eq!(recorded.load(Ordering::SeqCst), 1);
}
