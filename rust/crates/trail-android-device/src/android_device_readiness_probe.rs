//! The Doctor's checks of physical Android: the host's adb, then each device. Trail never turns a
//! setting on or unlocks the phone.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::{BoxFuture, join_all};
use time::format_description::well_known::Rfc3339;
use trail_android::AndroidDeviceUser;
use trail_android::adb::{AdbPairingControlling, AdbServerClient, AdbServerError};
use trail_android::command::{AndroidCommand, CommandRunner, SharedCommandRunner};
use trail_base::{DeviceId, TrailResult};
use trail_device::{
    DeviceLockState, DiagnosticField, HostToolchainEvidence, PhysicalDeviceDiagnostic, PhysicalDevicePairingDiagnostic,
    PhysicalDeviceReadiness, ReadinessCheck, ReadinessCheckStatus, SafeDiagnostic,
};
use trail_logging::{Area, LogValue, Logger};

use crate::{
    AndroidADBServerStarter, AndroidDeviceDescriptorMapper, AndroidDeviceShellRunning, AndroidKeyguardObservation,
    AndroidLocalNetworkEvidence, AndroidPhysicalDeviceObservation, AndroidProcessStartTime, AndroidWirelessPairing,
};

static LOG: Logger = Logger::new(Area::Android, "device.doctor");

/// What the host checks need from the adb server: its protocol version (`host:version`).
#[async_trait]
pub trait AdbServerVersionReading: Send + Sync {
    async fn server_version(&self) -> Result<usize, AdbServerError>;
}

#[async_trait]
impl AdbServerVersionReading for AdbServerClient {
    async fn server_version(&self) -> Result<usize, AdbServerError> {
        AdbServerClient::server_version(self).await
    }
}

/// What the host checks found: the checks themselves, plus the facts the probe builds on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidHostReadinessOutcome {
    pub host_checks: Vec<ReadinessCheck>,
    /// The adb the Doctor resolved, as it reported itself. `None` without a resolved adb.
    pub toolchain: Option<HostToolchainEvidence>,
    /// False when the adb server did not answer, even after Trail started it once.
    pub server_reachable: bool,
}

impl AndroidHostReadinessOutcome {
    /// The `adb_server` check's diagnostic, when the server is out.
    pub fn server_diagnostic(&self) -> Option<&SafeDiagnostic> {
        let server = self.host_checks.iter().find(|check| check.code == AndroidHostReadinessChecks::SERVER_CODE)?;
        server.diagnostic.as_ref()
    }
}

/// What `adb version` printed: the client's protocol version (`1.0.N`, the same N the server's
/// `host:version` answers) and the SDK platform-tools version (`Version 37.0.1-14910828`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidADBClientVersion {
    pub protocol_version: usize,
    /// Platform-tools version without the build suffix, e.g. `37.0.1`.
    pub tools_version: Option<String>,
    /// The build suffix after the dash, e.g. `14910828`.
    pub tools_build: Option<String>,
}

impl AndroidADBClientVersion {
    /// `None` when the banner is not there.
    pub fn parse(output: &str) -> Option<Self> {
        let mut banner = output.lines().filter_map(|line| line.trim().strip_prefix("Android Debug Bridge version "));
        let protocol_version = banner.next()?.rsplit('.').next()?.parse().ok()?;
        let version = output.lines().find_map(|line| line.trim().strip_prefix("Version "));
        let (tools, build) = match version.map(|version| version.split_once('-').unwrap_or((version, ""))) {
            Some((tools, build)) => (Some(tools), Some(build)),
            None => (None, None),
        };
        let present = |text: Option<&str>| text.filter(|text| !text.is_empty()).map(str::to_owned);
        Some(Self { protocol_version, tools_version: present(tools), tools_build: present(build) })
    }
}

type EvidenceReading = Arc<dyn Fn() -> AndroidLocalNetworkEvidence + Send + Sync>;
type ServerStartRecording = Arc<dyn Fn(AndroidProcessStartTime) -> BoxFuture<'static, ()> + Send + Sync>;
type StarterReading = Arc<dyn Fn() -> BoxFuture<'static, AndroidADBServerStarter> + Send + Sync>;

/// The Doctor's host-wide checks of physical Android: the adb server and the adb client Trail
/// resolved. Read-only except for one thing: when nothing listens on port 5037, the adb of the SDK
/// is asked to `start-server` once. Trail never kills or restarts a server.
#[derive(Clone)]
pub struct AndroidHostReadinessChecks {
    /// The SDK adb the daemon resolved; `None` when Sessions are not configured.
    pub adb_path: Option<PathBuf>,
    pub server_reader: Arc<dyn AdbServerVersionReading>,
    pub executor: SharedCommandRunner,
    /// Called only when the server is down: true exactly once per process, so `start-server` runs
    /// at most once however many probes follow.
    pub claim_server_start: Arc<dyn Fn() -> bool + Send + Sync>,
    /// Reads the server's mDNS (`host:mdns:check`); `None` skips the `adb_mdns` check.
    pub mdns: Option<Arc<dyn AdbPairingControlling>>,
    /// The wireless pairing's evidence about Local Network access; `None` skips
    /// `adb_local_network`.
    pub local_network: Option<EvidenceReading>,
    /// Called after the once-per-process `start-server` when the server then answered: the listening
    /// server is Trail's, and the record says so.
    pub record_server_start: Option<ServerStartRecording>,
    /// Who started the server that listens; `None` leaves the `adb_local_network` check without it.
    pub adb_server_starter: Option<StarterReading>,
}

impl AndroidHostReadinessChecks {
    pub const SERVER_CODE: &'static str = "adb_server";
    pub const CLIENT_MATCH_CODE: &'static str = "adb_client_match";
    pub const MDNS_CODE: &'static str = "adb_mdns";
    pub const LOCAL_NETWORK_CODE: &'static str = "adb_local_network";
    const ADB_VERSION_TIMEOUT: Duration = Duration::from_secs(5);
    const START_SERVER_TIMEOUT: Duration = Duration::from_secs(15);

    #[cfg(target_os = "macos")]
    const OTHER_PROGRAM_SERVER_MESSAGE: &'static str = "The adb server was started by another program without Local \
         Network access. Restart it from Trail (other programs that use adb reconnect in about a second).";
    #[cfg(not(target_os = "macos"))]
    const OTHER_PROGRAM_SERVER_MESSAGE: &'static str = "The adb server was started by another program and does not reach the \
         network. Restart it from Trail (other programs that use adb reconnect in about a second).";
    #[cfg(target_os = "macos")]
    const TRAIL_LOST_ACCESS_MESSAGE: &'static str = "The adb server Trail started has no Local Network access: Trail \
         lost the permission (a new build), or Trail runs from a terminal without the app. Allow Local Network for \
         Trail, or for that terminal app, in System Settings.";
    #[cfg(not(target_os = "macos"))]
    const TRAIL_LOST_ACCESS_MESSAGE: &'static str = "The adb server Trail started does not reach the phone over the \
         network. Check that both are on the same network.";

    pub async fn run(&self) -> TrailResult<AndroidHostReadinessOutcome> {
        let mut server_version = self.read_server_version().await;
        if server_version.is_none()
            && let Some(adb_path) = &self.adb_path
            && (self.claim_server_start)()
        {
            let started_at = AndroidProcessStartTime::now();
            self.start_server(adb_path).await;
            server_version = self.read_server_version().await;
            if server_version.is_some()
                && let Some(record) = &self.record_server_start
            {
                record(started_at).await;
            }
        }
        let client = self.read_client_version().await;

        let mut host_checks = vec![Self::server_check(server_version)?];
        if let Some(server_version) = server_version {
            host_checks.push(Self::client_match_check(self.adb_path.is_some(), client.as_ref(), server_version)?);
            if let Some(mdns) = &self.mdns {
                host_checks.push(Self::mdns_check(&**mdns).await?);
            }
            if let Some(local_network) = &self.local_network {
                let evidence = local_network();
                let starter = match (&evidence, &self.adb_server_starter) {
                    (AndroidLocalNetworkEvidence::Denied(_), Some(starter)) => Some(starter().await),
                    _ => None,
                };
                host_checks.extend(Self::local_network_check(evidence, starter)?);
            }
        }
        Ok(AndroidHostReadinessOutcome {
            host_checks,
            toolchain: self.evidence(client),
            server_reachable: server_version.is_some(),
        })
    }

    /// The adb of the SDK, as it reports itself, for the toolchain evidence alone.
    pub async fn toolchain_evidence(&self) -> Option<HostToolchainEvidence> {
        self.evidence(self.read_client_version().await)
    }

    fn evidence(&self, client: Option<AndroidADBClientVersion>) -> Option<HostToolchainEvidence> {
        let client = client?;
        let path = self.adb_path.as_ref()?.to_string_lossy().into_owned();
        let mut evidence = HostToolchainEvidence::new("android_sdk", path, client.tools_version?);
        evidence.build = client.tools_build;
        Some(evidence)
    }

    pub(crate) fn server_check(version: Option<usize>) -> TrailResult<ReadinessCheck> {
        match version {
            Some(version) => ReadinessCheck::passed(
                Self::SERVER_CODE,
                Some(SafeDiagnostic::new(
                    "adb_server_running",
                    "The adb server answers on port 5037.",
                    vec![DiagnosticField::new("serverVersion", version.to_string())],
                )),
            ),
            None => ReadinessCheck::new(
                Self::SERVER_CODE,
                ReadinessCheckStatus::Blocked,
                Some(SafeDiagnostic::new(
                    "adb_server_unavailable",
                    "The adb server is not running on port 5037.",
                    vec![DiagnosticField::new("port", "5037")],
                )),
            ),
        }
    }

    pub(crate) fn client_match_check(
        has_adb: bool,
        client: Option<&AndroidADBClientVersion>,
        server_version: usize,
    ) -> TrailResult<ReadinessCheck> {
        let code = Self::CLIENT_MATCH_CODE;
        if !has_adb {
            return unknown(
                code,
                "adb_client_unresolved",
                "No adb executable is configured, so its version could not be compared with the server's.",
            );
        }
        let Some(client) = client else {
            return unknown(
                code,
                "adb_client_unreadable",
                "The adb version could not be read, so it was not compared with the server's.",
            );
        };
        if client.protocol_version == server_version {
            return ReadinessCheck::passed(code, None);
        }
        ReadinessCheck::new(
            code,
            ReadinessCheckStatus::Attention,
            Some(SafeDiagnostic::new(
                "adb_server_version_mismatch",
                "The running adb server is not the one this adb belongs to; two adb installs restart each other's \
                 server and the phone drops.",
                vec![
                    DiagnosticField::new("serverVersion", server_version.to_string()),
                    DiagnosticField::new("clientVersion", client.protocol_version.to_string()),
                ],
            )),
        )
    }

    /// Whether the adb server's mDNS runs: QR pairing and finding a device's pairing service need it
    /// (a code plus the device's address keeps working without it).
    pub(crate) async fn mdns_check(mdns: &dyn AdbPairingControlling) -> TrailResult<ReadinessCheck> {
        match mdns.is_mdns_running().await {
            Ok(true) => ReadinessCheck::passed(Self::MDNS_CODE, None),
            Ok(false) => ReadinessCheck::new(
                Self::MDNS_CODE,
                ReadinessCheckStatus::Attention,
                Some(PhysicalDevicePairingDiagnostic::AdbMdnsUnavailable.diagnostic(
                    "The adb server's mDNS is off: pairing by QR code and finding a phone on the network do not work. \
                     Pairing with a code and the phone's address still does.",
                    Vec::new(),
                )),
            ),
            Err(error) => {
                LOG.debug("adb server did not answer host:mdns:check", &[("error", LogValue::error(&error))]);
                unknown(Self::MDNS_CODE, "adb_mdns_unreadable", "The adb server's mDNS state could not be read.")
            }
        }
    }

    /// Local Network access of the adb server, by evidence (never a probe): a live network route
    /// passes; a recorded `No route to host` blocks; nothing seen lists no check.
    pub(crate) fn local_network_check(
        evidence: AndroidLocalNetworkEvidence,
        starter: Option<AndroidADBServerStarter>,
    ) -> TrailResult<Option<ReadinessCheck>> {
        let code = Self::LOCAL_NETWORK_CODE;
        let date = match evidence {
            AndroidLocalNetworkEvidence::Reachable => return ReadinessCheck::passed(code, None).map(Some),
            AndroidLocalNetworkEvidence::None => return Ok(None),
            AndroidLocalNetworkEvidence::Denied(date) => date,
        };
        // Whole seconds of a valid date always have this form.
        let observed_at = date.replace_nanosecond(0).unwrap_or(date).format(&Rfc3339).unwrap_or_default();
        let mut fields = vec![DiagnosticField::new("observedAt", observed_at)];
        let mut message = AndroidWirelessPairing::LOCAL_NETWORK_MESSAGE;
        if let Some(starter) = starter {
            fields.push(DiagnosticField::new("adbServerStarter", starter.as_str()));
            if starter == AndroidADBServerStarter::ThisTrail {
                message = Self::TRAIL_LOST_ACCESS_MESSAGE;
            } else {
                message = Self::OTHER_PROGRAM_SERVER_MESSAGE;
                fields.push(DiagnosticField::new("fix", "adb-server"));
            }
        }
        let diagnostic = PhysicalDevicePairingDiagnostic::LocalNetworkDenied.diagnostic(message, fields);
        ReadinessCheck::new(code, ReadinessCheckStatus::Blocked, Some(diagnostic)).map(Some)
    }

    async fn read_server_version(&self) -> Option<usize> {
        let version = self.server_reader.server_version().await;
        version
            .inspect_err(|error| {
                LOG.debug("adb server did not answer host:version", &[("error", LogValue::error(error))]);
            })
            .ok()
    }

    async fn start_server(&self, adb_path: &std::path::Path) {
        let command = AndroidCommand::new(adb_path, ["start-server"]);
        match self.executor.run(command, Self::START_SERVER_TIMEOUT).await {
            Ok(result) if result.termination.succeeded() => {}
            Ok(result) => LOG.debug(
                "adb start-server did not succeed",
                &[("termination", LogValue::private(format!("{:?}", result.termination)))],
            ),
            Err(error) => LOG.debug("adb start-server could not run", &[("error", LogValue::error(&error))]),
        }
    }

    async fn read_client_version(&self) -> Option<AndroidADBClientVersion> {
        let command = AndroidCommand::new(self.adb_path.as_ref()?, ["version"]);
        match self.executor.run(command, Self::ADB_VERSION_TIMEOUT).await {
            Ok(result) => {
                let version =
                    AndroidADBClientVersion::parse(&result.standard_output).filter(|_| result.termination.succeeded());
                if version.is_none() {
                    LOG.debug(
                        "adb version output not understood",
                        &[("termination", LogValue::private(format!("{:?}", result.termination)))],
                    );
                }
                version
            }
            Err(error) => {
                LOG.debug("adb version could not run", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }
}

/// The Doctor's checks of one physical Android device. One `adb shell` round trip reads settings
/// and probes. The one probe that is not a pure read is `input keyevent 0` (`KEYCODE_UNKNOWN`, no
/// app handles it): it injects input, so a daemon runs it only on a device it owns
/// (`may_probe_input`); for any other device the script omits it and the input check is `unknown`
/// (`device_not_owned`).
#[derive(Clone)]
pub struct AndroidDeviceReadinessChecks {
    shell: Arc<dyn AndroidDeviceShellRunning>,
    may_probe_input: Arc<dyn Fn(&DeviceId) -> bool + Send + Sync>,
}

impl AndroidDeviceReadinessChecks {
    pub const AUTHORIZATION_CODE: &'static str = "adb_authorization";
    pub const OS_VERSION_CODE: &'static str = "os_version";
    pub const INPUT_INJECTION_CODE: &'static str = "input_injection";
    pub const RUNNER_INSTALLED_CODE: &'static str = "runner_installed";
    pub const INSTALL_VERIFICATION_CODE: &'static str = "install_verification";
    pub const SCREEN_LOCK_CODE: &'static str = "screen_lock";
    pub const STAY_AWAKE_CODE: &'static str = "stay_awake";

    /// The shell has this long per device; devices run in parallel, so the whole probe stays below
    /// it.
    pub const SHELL_TIMEOUT: Duration = Duration::from_secs(3);

    const INPUT_MARKER: &'static str = "@@trail-rc-input=";
    const PACKAGE_MARKER: &'static str = "@@trail-rc-pm=";
    const VERIFIER_MARKER: &'static str = "@@trail-verifier=";
    const STAY_AWAKE_MARKER: &'static str = "@@trail-stay=";
    const KEYGUARD_MARKER: &'static str = "@@trail-keyguard:begin";

    const RUNNER_PACKAGE: &'static str = "app.vivaz.trail.runner";

    pub fn new(
        shell: Arc<dyn AndroidDeviceShellRunning>,
        may_probe_input: Arc<dyn Fn(&DeviceId) -> bool + Send + Sync>,
    ) -> Self {
        Self { shell, may_probe_input }
    }

    /// One script, one round trip. The exit codes are echoed, never inferred from text.
    /// `probe_input` false leaves out the input-injection probe (the device is not this daemon's).
    pub(crate) fn script(probe_input: bool) -> String {
        let input =
            if probe_input { format!("input keyevent 0; echo \"{}$?\"; ", Self::INPUT_MARKER) } else { String::new() };
        format!(
            "{input}pm path {user} {runner} >/dev/null 2>&1; echo \"{package}$?\"; \
             echo \"{verifier}$(settings get global verifier_verify_adb_installs 2>/dev/null)\"; \
             echo \"{stay}$(settings get global stay_on_while_plugged_in 2>/dev/null)\"; \
             echo '{keyguard}'; {keyguard_script}",
            user = AndroidDeviceUser::DEVICE_SCRIPT_FLAG,
            runner = Self::RUNNER_PACKAGE,
            package = Self::PACKAGE_MARKER,
            verifier = Self::VERIFIER_MARKER,
            stay = Self::STAY_AWAKE_MARKER,
            keyguard = Self::KEYGUARD_MARKER,
            keyguard_script = AndroidKeyguardObservation::SHELL_SCRIPT,
        )
    }

    /// One entry per observed device, in the observations' order, devices read in parallel.
    pub async fn run(&self, observations: &[AndroidPhysicalDeviceObservation]) -> Vec<PhysicalDeviceReadiness> {
        let read = join_all(observations.iter().map(|observation| self.checks_for(observation))).await;
        let mut devices = Vec::with_capacity(observations.len());
        for (observation, checks) in observations.iter().zip(read) {
            match checks {
                Ok(checks) => devices.push(PhysicalDeviceReadiness::new(
                    observation.device_id.clone(),
                    observation.model.clone().unwrap_or_else(|| observation.serial_number.clone()),
                    checks,
                )),
                Err(error) => LOG.debug(
                    "device checks could not be built",
                    &[("device", LogValue::id(&observation.serial_number)), ("error", LogValue::error(&error))],
                ),
            }
        }
        devices
    }

    async fn checks_for(&self, observation: &AndroidPhysicalDeviceObservation) -> TrailResult<Vec<ReadinessCheck>> {
        let Some(route) = observation.active_route() else { return Self::checks(observation, None, true) };
        let probe_input = (self.may_probe_input)(&observation.device_id);
        let script = Self::script(probe_input);
        let output = self.shell.run(&route.adb_serial, &script, Self::SHELL_TIMEOUT).await;
        let output = output
            .inspect_err(|error| {
                LOG.debug(
                    "device readiness shell did not answer",
                    &[("device", LogValue::id(&observation.serial_number)), ("error", LogValue::error(error))],
                );
            })
            .ok();
        Self::checks(observation, output.as_deref(), probe_input)
    }

    /// The checks for one device. `output` is what the script printed; `None` when it did not run or
    /// did not answer, which leaves the shell checks `unknown`. Without a usable route only the
    /// authorization check (and the OS version, when known) is returned.
    pub(crate) fn checks(
        observation: &AndroidPhysicalDeviceObservation,
        output: Option<&str>,
        input_probed: bool,
    ) -> TrailResult<Vec<ReadinessCheck>> {
        let mut checks = vec![Self::authorization_check(observation)?];
        if let Some(sdk_level) = observation.identity.as_ref().and_then(|identity| identity.sdk_level) {
            checks.push(Self::os_version_check(sdk_level)?);
        }
        if observation.active_route().is_none() {
            return Ok(checks);
        }
        let Some(output) = output else {
            for code in
                [Self::INPUT_INJECTION_CODE, Self::RUNNER_INSTALLED_CODE, Self::SCREEN_LOCK_CODE, Self::STAY_AWAKE_CODE]
            {
                checks.push(unknown(code, "adb_shell_unavailable", "The device did not answer the check in time.")?);
            }
            return Ok(checks);
        };

        let output = output.replace('\r', "");
        let code_of = |marker| value(marker, &output).and_then(|code| code.parse::<i64>().ok());
        let package = code_of(Self::PACKAGE_MARKER);
        let keyguard = output
            .split_once(Self::KEYGUARD_MARKER)
            .and_then(|(_, keyguard)| AndroidKeyguardObservation::parse(keyguard));

        checks.push(if input_probed {
            Self::input_injection_check(code_of(Self::INPUT_MARKER))?
        } else {
            unknown(
                Self::INPUT_INJECTION_CODE,
                "device_not_owned",
                "The input probe was not run: this Trail does not use the device.",
            )?
        });
        checks.push(Self::runner_installed_check(package)?);
        if package == Some(1) {
            checks.push(Self::install_verification_check(value(Self::VERIFIER_MARKER, &output))?);
        }
        checks.push(Self::screen_lock_check(keyguard)?);
        checks.push(Self::stay_awake_check(value(Self::STAY_AWAKE_MARKER, &output))?);
        Ok(checks)
    }

    fn authorization_check(observation: &AndroidPhysicalDeviceObservation) -> TrailResult<ReadinessCheck> {
        if observation.active_route().is_some() {
            return ReadinessCheck::passed(Self::AUTHORIZATION_CODE, None);
        }
        let diagnostic =
            observation.diagnostic().unwrap_or_else(|| PhysicalDeviceDiagnostic::DeviceDisconnected.diagnostic());
        ReadinessCheck::new(Self::AUTHORIZATION_CODE, ReadinessCheckStatus::Blocked, Some(diagnostic))
    }

    fn os_version_check(sdk_level: i64) -> TrailResult<ReadinessCheck> {
        let minimum = AndroidDeviceDescriptorMapper::MINIMUM_SDK_LEVEL;
        let fields = vec![
            DiagnosticField::new("sdkLevel", sdk_level.to_string()),
            DiagnosticField::new("minimumSdkLevel", minimum.to_string()),
        ];
        if sdk_level >= minimum {
            let supported = SafeDiagnostic::new("os_version_supported", "The Android version is supported.", fields);
            return ReadinessCheck::passed(Self::OS_VERSION_CODE, Some(supported));
        }
        ReadinessCheck::new(
            Self::OS_VERSION_CODE,
            ReadinessCheckStatus::Blocked,
            Some(PhysicalDeviceDiagnostic::OsVersionUnsupported.diagnostic_with_fields(fields)),
        )
    }

    /// Decided by the exit code of `input`, never by the text of its exception.
    fn input_injection_check(return_code: Option<i64>) -> TrailResult<ReadinessCheck> {
        match return_code {
            Some(0) => ReadinessCheck::passed(Self::INPUT_INJECTION_CODE, None),
            Some(code) => ReadinessCheck::new(
                Self::INPUT_INJECTION_CODE,
                ReadinessCheckStatus::Blocked,
                Some(PhysicalDeviceDiagnostic::BlockedByVendor.diagnostic_with_fields(vec![
                    DiagnosticField::new("gate", "input_injection"),
                    DiagnosticField::new("exitCode", code.to_string()),
                ])),
            ),
            None => unreadable(Self::INPUT_INJECTION_CODE, "The input probe printed no exit code."),
        }
    }

    fn runner_installed_check(return_code: Option<i64>) -> TrailResult<ReadinessCheck> {
        match return_code {
            Some(0) => ReadinessCheck::passed(
                Self::RUNNER_INSTALLED_CODE,
                Some(SafeDiagnostic::new(
                    "runner_installed",
                    "The Trail Helper stays installed between Sessions.",
                    vec![DiagnosticField::new("removeCommand", format!("adb uninstall {}", Self::RUNNER_PACKAGE))],
                )),
            ),
            Some(1) => ReadinessCheck::new(
                Self::RUNNER_INSTALLED_CODE,
                ReadinessCheckStatus::Attention,
                Some(SafeDiagnostic::new(
                    "runner_not_installed",
                    "Installed on the first Session; the phone may ask to confirm.",
                    Vec::new(),
                )),
            ),
            _ => unreadable(Self::RUNNER_INSTALLED_CODE, "The Runner probe printed no usable exit code."),
        }
    }

    /// Only asked while the Runner is missing: Play Protect can hold its install (`1` or unset = on).
    fn install_verification_check(setting: Option<&str>) -> TrailResult<ReadinessCheck> {
        match setting {
            Some("0") => ReadinessCheck::passed(Self::INSTALL_VERIFICATION_CODE, None),
            Some(setting @ ("1" | "null")) => ReadinessCheck::new(
                Self::INSTALL_VERIFICATION_CODE,
                ReadinessCheckStatus::Attention,
                Some(SafeDiagnostic::new(
                    "adb_install_verification_on",
                    "The phone verifies apps installed over adb; Play Protect may hold the Runner install.",
                    vec![DiagnosticField::new("setting", setting)],
                )),
            ),
            _ => unreadable(Self::INSTALL_VERIFICATION_CODE, "The install verification setting could not be read."),
        }
    }

    fn screen_lock_check(keyguard: Option<AndroidKeyguardObservation>) -> TrailResult<ReadinessCheck> {
        let Some(keyguard) = keyguard else {
            return unreadable(Self::SCREEN_LOCK_CODE, "The lock screen state could not be read.");
        };
        if keyguard.lock_state() == DeviceLockState::Unlocked {
            return ReadinessCheck::passed(Self::SCREEN_LOCK_CODE, None);
        }
        let hint = vec![DiagnosticField::new("hint", "Unlock the phone; Trail never unlocks it.")];
        ReadinessCheck::new(
            Self::SCREEN_LOCK_CODE,
            ReadinessCheckStatus::Attention,
            Some(PhysicalDeviceDiagnostic::RequiresUnlock.diagnostic_with_fields(hint)),
        )
    }

    /// `stay_on_while_plugged_in` is a bit mask of power sources: `0` is off.
    fn stay_awake_check(setting: Option<&str>) -> TrailResult<ReadinessCheck> {
        match setting.and_then(|setting| setting.parse::<i64>().ok()) {
            None => unreadable(Self::STAY_AWAKE_CODE, "The stay awake setting could not be read."),
            Some(0) => ReadinessCheck::new(
                Self::STAY_AWAKE_CODE,
                ReadinessCheckStatus::Attention,
                Some(SafeDiagnostic::new(
                    "stay_awake_off",
                    "The screen turns off while charging and the mirror goes black. Turn on Stay awake in Developer \
                     options; Trail never does.",
                    vec![DiagnosticField::new("setting", "stay_on_while_plugged_in")],
                )),
            ),
            Some(_) => ReadinessCheck::passed(Self::STAY_AWAKE_CODE, None),
        }
    }
}

fn unknown(code: &str, reason: &str, message: &str) -> TrailResult<ReadinessCheck> {
    let diagnostic = SafeDiagnostic::new(reason, message, Vec::new());
    ReadinessCheck::new(code, ReadinessCheckStatus::Unknown, Some(diagnostic))
}

fn unreadable(code: &str, message: &str) -> TrailResult<ReadinessCheck> {
    unknown(code, "adb_shell_output_unreadable", message)
}

/// The text after `marker` on the first line that starts with it, trimmed; `None` when absent or
/// empty.
fn value<'a>(marker: &str, output: &'a str) -> Option<&'a str> {
    let value = output.lines().find_map(|line| line.strip_prefix(marker))?.trim();
    (!value.is_empty()).then_some(value)
}

#[cfg(test)]
mod tests;
