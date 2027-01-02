use std::collections::BTreeMap;
use trail_base::this_host;

use async_trait::async_trait;
use futures_util::StreamExt;
use serde::Serialize;
use trail_args::{Arg, arg_enum, arguments};
use trail_client::{
    DaemonStatus, RunningDaemon, TrailClientError, TrailClientErrorCode, TrailClientResult, device_use_failure,
};
use trail_client_models::{
    DaemonShutdownResult, DeviceEnvironment, DeviceListBrief, DeviceLockState, DevicePlatform, HostPlatformSetup,
    HostPlatformSetupReason, HostReadinessProbe, HostReadinessReport, HostReadinessStatus, HostToolchainEvidence,
    PhysicalDevicePreferences, ReadinessCheck, ReadinessCheckStatus, SessionHoldEvent,
};

use trail_logging::{Area, LogValue, Logger};

use crate::environment::{CommandEnvironment, CommandSessionHold};
use crate::*;

static LOG: Logger = Logger::new(Area::Cli, "daemon");

arg_enum! {
    pub enum DeviceWifiOnPlugCommandValue {
        On = "on",
        Off = "off",
    }
}

pub struct TrailCommand;

impl TrailCommand {
    pub fn command() -> Command {
        Command::new("trail")
            .about("Inspect and control Trail device sessions.")
            .subcommand(DaemonCommand::command())
            .subcommand(DoctorCommand::command())
            .subcommand(DevicesCommand::command())
            .subcommand(InstanceCommand::command())
            .subcommand(ToolsCommand::command())
            .subcommand(ApplicationCommand::command())
            .subcommand(LogsCommand::command())
            .subcommand(AppDataCommand::command())
            .subcommand(PerformanceCommand::command())
            .subcommand(AccessibilityCommand::command())
            .subcommand(LocationCommand::command())
            .subcommand(PermissionsCommand::command())
            .subcommand(BiometricsCommand::command())
            .subcommand(ClipboardCommand::command())
            .subcommand(ScreenReaderCommandGroup::command())
            .subcommand(RegionalCommand::command())
            .subcommand(NetworkCommand::command())
            .subcommand(ReactNativeCommand::command())
            .subcommand(CameraCommand::command())
            .subcommand(MicrophoneCommand::command())
            .subcommand(SoundCommand::command())
            .subcommand(ScreenCommand::command())
            .subcommand(StreamCommand::command())
            .subcommand(SnapshotCommand::command())
            .subcommand(ScrollCommand::command())
            .subcommand(WaitCommand::command())
            .subcommand(InputTapCommand::command())
            .subcommand(InputDoubleTapCommand::command())
            .subcommand(InputLongPressCommand::command())
            .subcommand(InputSwipeCommand::command())
            .subcommand(InputDragCommand::command())
            .subcommand(InputPinchCommand::command())
            .subcommand(InputTypeCommand::command())
            .subcommand(InputFillCommand::command())
            .subcommand(InputClearCommand::command())
            .subcommand(InputKeyCommand::command())
            .subcommand(InputButtonCommand::command())
            .subcommand(InputHomeCommand::command())
            .subcommand(InputBackCommand::command())
            .subcommand(InputAppSwitcherCommand::command())
            .subcommand(InputShakeCommand::command())
            .subcommand(ScenarioCommand::command())
            .subcommand(BatchCommand::command())
            .subcommand(AssertCommand::command())
            .subcommand(MCPCommand::command())
            .subcommand(SessionsCommand::command())
            .subcommand(SessionCommand::command())
            .subcommand(SimulatorCommand::command())
            .subcommand(RemoteCommand::command())
            .subcommand(NetworkSharingCommand::command())
            .subcommand(WebCommand::command())
            .subcommand(FoldCommand::command())
            .subcommand(RotateCommand::command())
            .subcommand(RotationCommand::command())
            .subcommand(CaptureCommand::command())
            .subcommand(GuideCommand::command())
            .subcommand(IntegrationsCommand::command())
            .subcommand(CLICommand::command())
            .subcommand(CrashCommand::command())
            .subcommand(DiagnosticsCommand::command())
            .subcommand(QuitSettingsCommand::command())
            .subcommand(UpdateCommand::command())
            .subcommand(SetupCommand::command())
            .subcommand(ObserveCommand::command())
            .version(version_text())
    }
}

pub struct DaemonCommand;

impl DaemonCommand {
    pub fn command() -> Command {
        Command::new("daemon")
            .about("Manage the local Trail daemon.")
            .subcommand(DaemonStartCommand::command())
            .subcommand(DaemonStatusCommand::command())
            .subcommand(DaemonHealthCommand::command())
            .subcommand(DaemonStopCommand::command())
    }
}

arguments! {
    pub struct DaemonStartCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DaemonStartCommand {
    pub fn command() -> Command {
        Command::new("start").parses::<Self>()
    }
}

arguments! {
    pub struct DaemonStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DaemonStatusCommand {
    pub fn command() -> Command {
        Command::new("status").parses::<Self>()
    }
}

arguments! {
    /// The daemon's view of each platform adapter. Never starts a stopped daemon.
    pub struct DaemonHealthCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DaemonHealthCommand {
    pub fn command() -> Command {
        Command::new("health").about("Show the health of each platform adapter of the running daemon.").parses::<Self>()
    }
}

arguments! {
    pub struct DaemonStopCommand {
        shutdown_devices: bool = Arg::flag().help("Shut down every started simulator and emulator before stopping the daemon. Physical devices stay on."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DaemonStopCommand {
    pub fn command() -> Command {
        Command::new("stop").parses::<Self>()
    }
}

pub struct DevicesCommand;

impl DevicesCommand {
    pub fn command() -> Command {
        Command::new("devices")
            .about("List, start, stop, restart, take over, use, prepare, release, forget and show devices; describe or download a device's 3D model; use and connect physical Android devices over Wi-Fi.")
            .subcommand(DevicesListCommand::command())
            .subcommand(OpenNotificationsCommand::command())
            .subcommand(DeviceStartCommand::command())
            .subcommand(DeviceStopCommand::command())
            .subcommand(DeviceRestartCommand::command())
            .subcommand(DeviceTakeOverCommand::command())
            .subcommand(DeviceControlCommand::command())
            .subcommand(DeviceUseCommand::command())
            .subcommand(DevicePrepareCommand::command())
            .subcommand(DeviceReleaseCommand::command())
            .subcommand(DeviceForgetCommand::command())
            .subcommand(DeviceDeleteCommand::command())
            .subcommand(DeviceWifiOnPlugCommand::command())
            .subcommand(DeviceShowCommand::command())
            .subcommand(DeviceModelCommand::command())
            .subcommand(DeviceFrameCommand::command())
            .subcommand(DeviceWifiCommand::command())
            .subcommand(DeviceConnectCommand::command())
            .subcommand(DeviceDisconnectCommand::command())
            .default_subcommand("list")
    }
}

arguments! {
    pub struct DevicesListCommand {
        json: bool = Arg::flag().help(help::JSON),
        follow: bool = Arg::flag().help("Print the list, then print it again on every change until interrupted (--json: NDJSON like `trail observe devices --json`)."),
    }
}

impl DevicesListCommand {
    pub fn command() -> Command {
        Command::new("list").about("List the discovered devices.").parses::<Self>()
    }
}

arguments! {
    /// Boots a simulator or emulator. Already started is a success, reported as such.
    pub struct DeviceStartCommand {
        device: String = Arg::argument().help("Device ID, short reference, exact name, or unique platform; the device may be stopped."),
        cold_boot: bool = Arg::flag().help("Power an Android Emulator on instead of restoring its saved quickboot snapshot."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceStartCommand {
    pub fn command() -> Command {
        Command::new("start").about("Start (boot) a device.").parses::<Self>()
    }
}

arguments! {
    /// Shuts a simulator or emulator down. Already stopped is a success, reported as such.
    pub struct DeviceStopCommand {
        device: String = Arg::argument().help(help::DEVICE_SELECTOR),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceStopCommand {
    pub fn command() -> Command {
        Command::new("stop").about("Stop (shut down) a device.").parses::<Self>()
    }
}

arguments! {
    /// Retires the device's Session and boots it again: an Android Emulator reboots its guest in
    /// place, an iOS Simulator shuts down and boots. A stopped device is only started. A device with a
    /// screen lock comes back locked.
    pub struct DeviceRestartCommand {
        device: String = Arg::argument().help("Device ID, short reference, exact name, or unique platform; the device may be stopped."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceRestartCommand {
    pub fn command() -> Command {
        Command::new("restart").about("Restart (reboot) a device.").parses::<Self>()
    }
}

arguments! {
    /// Every Trail on a Mac sees the same devices, but one drives a device at a time. When another
    /// Trail (another build, worktree or data folder) has it, commands fail with `device_in_use`; this
    /// asks that Trail to let it go. Its Session ends, so it needs `--confirm` (like the MCP `take_over`).
    pub struct DeviceTakeOverCommand {
        device: String = Arg::argument().help(help::DEVICE_SELECTOR),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl DeviceTakeOverCommand {
    pub fn command() -> Command {
        Command::new("take-over")
            .about(concat!("Take a device over from another Trail on ", this_host!(), "; ends that Trail's Session (needs --confirm)."))
            .discussion("Needs --confirm: the other Trail's Session on the device ends and whatever it was doing there is interrupted.")
            .parses::<Self>()
    }
}

arguments! {
    /// Forgets a known physical device that is not connected: Trail stops listing it. It is listed
    /// again, as connected, the next time it is plugged in or paired.
    pub struct DeviceForgetCommand {
        device: String = Arg::argument().help(help::DEVICE_SELECTOR),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl DeviceForgetCommand {
    pub fn command() -> Command {
        Command::new("forget").about("Forget a disconnected physical device: Trail stops listing it.").parses::<Self>()
    }
}

arguments! {
    /// Turns a virtual device off when it is on and deletes it from the host. Irreversible.
    pub struct DeviceDeleteCommand {
        device: String = Arg::argument().help(help::DEVICE_SELECTOR),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl DeviceDeleteCommand {
    pub fn command() -> Command {
        Command::new("delete")
            .about("Turn a virtual device off if it is on, then delete it. Irreversible.")
            .parses::<Self>()
    }
}

arguments! {
    /// Asks the daemon to keep a physical device open for the user: it ends in use, and stays in use
    /// (also across a lost cable or network) until `trail devices release`. A directed command opens and
    /// releases a device by itself; this is only for keeping it open.
    pub struct DeviceUseCommand {
        device: String = Arg::argument().help(help::DEVICE_SELECTOR),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceUseCommand {
    pub fn command() -> Command {
        Command::new("use")
            .about("Keep a connected physical device open (in use) until `trail devices release`.")
            .parses::<Self>()
    }
}

arguments! {
    /// Xcode provides the developer services for a physical iPhone.
    pub struct DevicePrepareCommand {
        device: String = Arg::argument().help(help::DEVICE_SELECTOR),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl DevicePrepareCommand {
    pub fn command() -> Command {
        Command::new("prepare")
            .about("Use Xcode to prepare a connected iPhone and reopen its Session.")
            .discussion("When `trail doctor` reports a missing developer disk image, pass --confirm to mount it. Reconnecting interrupts other clients of this iPhone.")
            .parses::<Self>()
    }
}

arguments! {
    /// Stops using a device: the Session ends, so every other client of the device is interrupted
    /// (their commands fail with `device_not_ready`, reason `use_stopped`). Like the Desktop's Stop
    /// Using, it asks for `--confirm` when an agent or another CLI also uses the device.
    pub struct DeviceReleaseCommand {
        device: String = Arg::argument().help(help::DEVICE_SELECTOR),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl DeviceReleaseCommand {
    pub fn command() -> Command {
        Command::new("release")
            .about("Stop using a device; this interrupts other clients of it.")
            .discussion("Needs --confirm when an agent (MCP) or a CLI with an operation in progress (follow, observe, stream) is using the device, or when the device cannot be matched in the device list, because their commands fail with device_not_ready (use_stopped).")
            .parses::<Self>()
    }
}

arguments! {
    /// The daemon's opt-in: turn Wi-Fi debugging on for a physical device as soon as it is plugged in.
    /// Without an argument it prints the current value.
    pub struct DeviceWifiOnPlugCommand {
        value: Option<DeviceWifiOnPlugCommandValue> = Arg::argument().help("on or off; omit to print the current value."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceWifiOnPlugCommand {
    pub fn command() -> Command {
        Command::new("wifi-on-plug")
            .about("Show or set whether Trail turns on a plugged-in device's Wi-Fi route (off by default; privacy: it changes a setting on the device).")
            .discussion("With no argument, prints the current value. `on` turns the Wi-Fi route on for every device plugged in, now and later. `off` stops doing it and leaves the device's own Wi-Fi setting as it is.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SessionsCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SessionsCommand {
    pub fn command() -> Command {
        Command::new("sessions").parses::<Self>()
    }
}

pub struct SessionCommand;

impl SessionCommand {
    pub fn command() -> Command {
        Command::new("session")
            .about("Probe or hold a device Session.")
            .subcommand(SessionProbeCommand::command())
            .subcommand(SessionHoldCommand::command())
    }
}

arguments! {
    pub struct SessionProbeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl SessionProbeCommand {
    pub fn command() -> Command {
        Command::new("probe").parses::<Self>()
    }
}

arguments! {
    pub struct DeviceShowCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl DeviceShowCommand {
    pub fn command() -> Command {
        Command::new("show")
            .about("Explicitly show a device in Simulator.")
            .discussion("Trail never opens Simulator on its own, and input keeps working while it is open. Simulator is Xcode 26's; Xcode 27 dropped it, so there this fails and Trail's own mirror is how a device is watched.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct SessionHoldCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help("Emit Session events as NDJSON."),
    }
}

impl SessionHoldCommand {
    pub fn command() -> Command {
        Command::new("hold").parses::<Self>()
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DaemonStatusOutput {
    state: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    daemon: Option<RunningDaemon>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    host_readiness: Option<HostReadinessReport>,
}

#[derive(Serialize)]
struct DaemonStopOutput {
    state: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    shutdown: Option<DaemonShutdownResult>,
}

fn running_daemon_text(daemon: &RunningDaemon) -> String {
    format!(
        "Trail daemon is running.\nPID: {}\nURL: {}\nBoot ID: {}",
        daemon.process_id, daemon.base_url, daemon.daemon_boot_id
    )
}

#[async_trait]
impl TrailRun for DaemonStartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let daemon = with_progress(environment, self.json, "Starting daemon…", environment.ensure_daemon()).await?;
            output.success("daemon.start", &daemon, self.json, &running_daemon_text(&daemon))
        }
        .await;
        output.finish("daemon.start", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DaemonStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let mut payload = DaemonStatusOutput { state: "stopped", daemon: None, reason: None, host_readiness: None };
            let human = match environment.daemon_status().await? {
                DaemonStatus::Stopped => "Trail daemon is stopped.".to_owned(),
                DaemonStatus::Running(daemon) => {
                    // Only a running daemon is asked; status must never start one.
                    let mut platforms = Vec::new();
                    match environment.host_readiness().await {
                        Ok(report) => {
                            platforms = host_platform_lines(&report);
                            payload.host_readiness = Some(report);
                        }
                        Err(error) => {
                            LOG.debug("Host readiness could not be read.", &[("error", LogValue::private(&error))]);
                            output.diagnostic(
                                "host_readiness_unavailable",
                                "Platform readiness could not be read from the running daemon.",
                            );
                        }
                    }
                    let mut text = running_daemon_text(&daemon);
                    if let Some(version) = &daemon.product_version {
                        text.push_str(&format!("\nVersion: {version}"));
                    }
                    if let Some(executable) = &daemon.executable {
                        text.push_str(&format!("\nExecutable: {executable}"));
                    }
                    for platform in &platforms {
                        text.push('\n');
                        text.push_str(platform);
                    }
                    payload.state = "running";
                    payload.daemon = Some(daemon);
                    text
                }
                DaemonStatus::Indeterminate(reason) => {
                    payload.state = "indeterminate";
                    payload.reason = Some(reason.clone());
                    output.diagnostic("daemon_status_indeterminate", &reason);
                    format!("Trail daemon status is indeterminate: {reason}")
                }
            };
            output.success("daemon.status", &payload, self.json, &human)
        }
        .await;
        output.finish("daemon.status", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DaemonHealthCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let Some(health) = environment.daemon_health().await? else {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    "The Trail daemon is not running.",
                )
                .into());
            };
            let mut lines = vec![format!("Daemon boot ID: {}", health.daemon_boot_id)];
            lines.extend(health.adapters.iter().map(|adapter| {
                let reason =
                    adapter.diagnostic.as_ref().map(|found| format!(" ({})", found.message)).unwrap_or_default();
                format!("{}\t{}{reason}", adapter.adapter_id, raw(&adapter.status))
            }));
            output.success("daemon.health", &health, self.json, &lines.join("\n"))
        }
        .await;
        output.finish("daemon.health", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DaemonStopCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let shutdown = if self.shutdown_devices {
                with_progress(
                    environment,
                    self.json,
                    "Shutting down simulators and emulators and stopping daemon…",
                    environment.shutdown_daemon_and_devices(),
                )
                .await?
            } else {
                with_progress(environment, self.json, "Stopping daemon…", environment.shutdown_daemon()).await?
            };
            let (state, human) = if shutdown.is_none() {
                ("already_stopped", "Trail daemon is already stopped.")
            } else {
                ("stopping", "Trail daemon shutdown was accepted.")
            };
            output.success("daemon.stop", &DaemonStopOutput { state, shutdown }, self.json, human)
        }
        .await;
        output.finish("daemon.stop", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DevicesListCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            if self.follow {
                return follow_devices(self.json, environment).await;
            }
            let result = with_progress(environment, self.json, "Discovering devices…", environment.devices()).await?;
            let mut diagnostics = result.diagnostics.clone();
            diagnostics.extend(result.devices.iter().filter_map(|device| device.diagnostic.clone()));
            output.diagnostics(&diagnostics);
            // The brief list carries no lock state: it is a Session reading (`session probe`), and
            // reading it here would acquire a Session per device.
            let brief = DeviceListBrief::new(&result, &BTreeMap::new());
            output.success("devices", &brief, self.json, &device_list_brief_description(&brief))
        }
        .await;
        output.finish("devices", self.json, outcome)
    }
}

/// The brief list as a compact table: ref, state, platform/environment, use, name, then the
/// reader and the lock when there are any. No ids beyond the ref.
pub(crate) fn device_list_brief_description(brief: &DeviceListBrief) -> String {
    let mut lines: Vec<String> = if brief.devices.is_empty() {
        vec!["No devices discovered.".to_owned()]
    } else {
        brief
            .devices
            .iter()
            .map(|device| {
                let transport =
                    device.transport.as_ref().map(|transport| format!("({})", raw(transport))).unwrap_or_default();
                let model = device.model.as_ref().map(|model| format!(" ({model})")).unwrap_or_default();
                let reader =
                    device.screen_reader.as_ref().map(|reader| format!("\t{} on", raw(reader))).unwrap_or_default();
                let lock = device.lock.as_ref().map(|lock| format!("\t{}", raw(lock))).unwrap_or_default();
                format!(
                    "{}\t{}\t{}/{}{transport}\t{}\t{}{model}{reader}{lock}",
                    device.reference,
                    raw(&device.state),
                    raw(&device.platform),
                    raw(&device.environment),
                    raw(&device.usage),
                    device.name,
                )
            })
            .collect()
    };
    lines.extend(brief.not_configured.iter().flatten().map(host_platform_setup_line));
    lines.join("\n")
}

#[async_trait]
impl TrailRun for DeviceStartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let receipt = with_progress(
                environment,
                self.json,
                "Starting device…",
                environment.start_device(&self.device, self.cold_boot),
            )
            .await?;
            let state = if receipt.already_started { "was already started" } else { "started" };
            let human = format!("{} ({}) {state}.", receipt.device.name, receipt.device.reference);
            output.success("devices.start", &receipt, self.json, &human)
        }
        .await;
        output.finish("devices.start", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceStopCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let receipt =
                with_progress(environment, self.json, "Stopping device…", environment.stop_device(&self.device))
                    .await?;
            let state = if receipt.already_stopped { "was already stopped" } else { "stopped" };
            let human = format!("{} ({}) {state}.", receipt.device.name, receipt.device.reference);
            output.success("devices.stop", &receipt, self.json, &human)
        }
        .await;
        output.finish("devices.stop", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceRestartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let receipt =
                with_progress(environment, self.json, "Restarting device…", environment.restart_device(&self.device))
                    .await?;
            let state = if receipt.was_stopped { "was stopped and is now started" } else { "restarted" };
            let human = format!("{} ({}) {state}.", receipt.device.name, receipt.device.reference);
            output.success("devices.restart", &receipt, self.json, &human)
        }
        .await;
        output.finish("devices.restart", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceTakeOverCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let device = &self.device;
        let outcome: Operation = async {
            // Without `--confirm` nothing runs: the same shape as forget and release.
            trail_base::DeviceId::check_system_selector(device).map_err(TrailClientError::from)?;
            if !self.confirmation.confirm {
                return Err(confirmation_required(
                    "Taking a device over needs your confirmation.",
                    "device_take_over",
                    format!(
                        "Taking over {device} ends the other Trail's Session on it and interrupts what it was doing."
                    ),
                )
                .into());
            }
            let receipt = with_progress(
                environment,
                self.json,
                "Asking the other Trail to let the device go…",
                environment.take_over_device(device),
            )
            .await?;
            let human = match &receipt.previous_holder {
                Some(holder) => {
                    let opening = if receipt.device_id.starts_with("ios-device:")
                        || receipt.device_id.starts_with("android-device:")
                    {
                        "; Trail is opening it"
                    } else {
                        ""
                    };
                    format!("{} is yours now{opening}; the Trail at {} let it go.", receipt.device_id, holder.data_home)
                }
                None => format!("{} was free; nothing to take over.", receipt.device_id),
            };
            output.success("devices.take-over", &receipt, self.json, &human)
        }
        .await;
        output.finish("devices.take-over", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceForgetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let device = &self.device;
        let outcome: Operation = async {
            // Without `--confirm` nothing runs: the same shape the daemon's own refusals print.
            trail_base::DeviceId::check_system_selector(device).map_err(TrailClientError::from)?;
            if !self.confirmation.confirm {
                return Err(confirmation_required(
                    "Forgetting a device needs your confirmation.",
                    "device_forget",
                    format!("Trail stops listing {device} until it is connected again."),
                )
                .into());
            }
            let receipt = environment.forget_device(device).await?;
            let human =
                format!("Forgot {device}. If Trail was using it, `trail devices release {device}` stops that first.");
            output.success("devices.forget", &receipt, self.json, &human)
        }
        .await;
        output.finish("devices.forget", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceDeleteCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let device = &self.device;
        let outcome: Operation = async {
            trail_base::DeviceId::check_system_selector(device).map_err(TrailClientError::from)?;
            if !self.confirmation.confirm {
                return Err(confirmation_required(
                    "Deleting a device needs your confirmation.",
                    "device_delete",
                    format!("Trail turns {device} off if it is on and deletes it, with its apps and data."),
                )
                .into());
            }
            let receipt = environment.delete_device(device).await?;
            output.success("devices.delete", &receipt, self.json, &format!("Deleted {device}."))
        }
        .await;
        output.finish("devices.delete", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DevicePrepareCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let device = &self.device;
        let outcome: Operation = async {
            if !self.confirmation.confirm {
                return Err(confirmation_required(
                    "Preparing an iPhone needs your confirmation.",
                    "device_prepare",
                    format!("Trail uses Xcode to mount the developer disk image on {device} and reconnects, interrupting other clients."),
                ).into());
            }
            let receipt = with_progress(environment, self.json, "Preparing iPhone…", environment.prepare_device(device)).await?;
            output.success("devices.prepare", &receipt, self.json, &format!("Prepared {}.", receipt.device_id))
        }.await;
        output.finish("devices.prepare", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceUseCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let device = &self.device;
        let outcome: Operation = async {
            let receipt =
                with_progress(environment, self.json, "Opening device…", environment.use_device(device)).await?;
            if let Some(failure) = device_use_failure(&receipt) {
                return Err(failure.into());
            }
            let human = format!("{} is in use. `trail devices release {device}` stops using it.", receipt.device_id);
            output.success("devices.use", &receipt, self.json, &human)
        }
        .await;
        output.finish("devices.use", self.json, outcome)
    }
}

/// Whether an agent, or a CLI with an operation in progress, also uses the device. A device the
/// list does not show under its ID, reference or exact name cannot be checked, so it counts as
/// shared.
async fn interrupts_other_clients(argument: &str, environment: &dyn CommandEnvironment) -> TrailClientResult<bool> {
    let list = environment.devices().await?;
    let found = list
        .devices
        .iter()
        .find(|device| device.device_id == argument || device.reference == argument || device.name == argument);
    Ok(found.is_none_or(|device| device.usage.as_ref().is_some_and(|usage| usage.has_agent_or_cli_client())))
}

#[async_trait]
impl TrailRun for DeviceReleaseCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let device = &self.device;
        let outcome: Operation = async {
            trail_base::DeviceId::check_system_selector(device).map_err(TrailClientError::from)?;
            if !self.confirmation.confirm && interrupts_other_clients(device, environment).await? {
                return Err(confirmation_required(
                    "Stopping use of a device other clients are using needs your confirmation.",
                    "device_release",
                    format!(
                        "Stopping use of {device} interrupts the agent or CLI using it: their commands fail with device_not_ready (use_stopped)."
                    ),
                )
                .into());
            }
            let receipt = environment.release_device(device).await?;
            let human = if receipt.released {
                format!("Stopped using {}.", receipt.device_id)
            } else {
                format!("{} was not in use.", receipt.device_id)
            };
            output.success("devices.release", &receipt, self.json, &human)
        }
        .await;
        output.finish("devices.release", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for DeviceWifiOnPlugCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let preferences = match self.value {
                Some(value) => {
                    environment
                        .set_physical_device_preferences(PhysicalDevicePreferences {
                            turn_on_wireless_when_plugged: value == DeviceWifiOnPlugCommandValue::On,
                        })
                        .await?
                }
                None => environment.physical_device_preferences().await?,
            };
            let value = if preferences.turn_on_wireless_when_plugged { "on" } else { "off" };
            output.success("devices.wifi-on-plug", &preferences, self.json, &format!("wifi-on-plug: {value}"))
        }
        .await;
        output.finish("devices.wifi-on-plug", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for SessionsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = with_progress(environment, self.json, "Reading Sessions…", environment.sessions()).await?;
            let human = if result.sessions.is_empty() {
                "No active Sessions.".to_owned()
            } else {
                result
                    .sessions
                    .iter()
                    .map(|session| {
                        format!(
                            "{}\t{}\tsession={} owners={} refcount={}",
                            session.device_id,
                            raw(&session.state),
                            session.session_id,
                            session.owners.len(),
                            session.refcount
                        )
                    })
                    .collect::<Vec<_>>()
                    .join("\n")
            };
            output.success("sessions", &result, self.json, &human)
        }
        .await;
        output.finish("sessions", self.json, outcome)
    }
}

/// The probe's lock line, with what to do while the lock screen holds the Session back.
pub(crate) fn device_lock_lines(lock: Option<DeviceLockState>) -> &'static str {
    match lock {
        None => "",
        Some(DeviceLockState::Locked) => {
            "\nDevice lock: locked. Stop and let the owner unlock it privately. Never request, enter or store the PIN."
        }
        Some(DeviceLockState::Unlocking) => {
            "\nDevice lock: unlocking — the device was unlocked and Trail is preparing it; retry shortly."
        }
        Some(DeviceLockState::Unlocked) => "\nDevice lock: unlocked",
    }
}

#[async_trait]
impl TrailRun for SessionProbeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result =
                with_progress(environment, self.json, "Preparing Session…", environment.probe_session(&selected))
                    .await?;
            let human = format!(
                "Session probe succeeded for {}.\nSession: {}\nRound trip: {} ms\nReleased: {}{}",
                result.session.device_id,
                result.session.session_id,
                swift_double(result.round_trip_milliseconds),
                result.released,
                device_lock_lines(result.device_lock)
            );
            output.success("session.probe", &result, self.json, &human)
        }
        .await;
        output.finish("session.probe", self.json, outcome)
    }
}

const HOST_CONFIGURATION_REQUIRED_LINE: &str =
    "No platform is configured: install Xcode 27 for iOS, or the Android SDK (adb + emulator) for Android.";

/// "iOS"/"Android" for the virtual platforms; a physical adapter is named apart ("Android device")
/// so its lines are never mistaken for the emulator's.
pub(crate) fn host_platform_name(platform: DevicePlatform, environment: Option<DeviceEnvironment>) -> String {
    let name = match platform {
        DevicePlatform::Ios => "iOS",
        DevicePlatform::Android => "Android",
    };
    if environment == Some(DeviceEnvironment::Physical) { format!("{name} device") } else { name.to_owned() }
}

pub(crate) fn host_platform_setup_line(setup: &HostPlatformSetup) -> String {
    let guidance = match setup.reason {
        HostPlatformSetupReason::XcodeNotInstalled => {
            "no Xcode is selected; install Xcode 26.2 or newer and select it with xcode-select to use iOS"
        }
        HostPlatformSetupReason::XcodeUnsupported => {
            "the selected Xcode is older than 26.2; select a newer one to use iOS"
        }
        HostPlatformSetupReason::MacOsUnsupported => "iOS needs macOS 26.3 or newer",
        HostPlatformSetupReason::AndroidSdkNotFound => {
            "Android SDK with the emulator not found; install it (set ANDROID_HOME) to use Android"
        }
    };
    format!("{}: not configured ({guidance})", host_platform_name(setup.platform, None))
}

/// Names the active toolchain and how it was named, indented under its platform, and says so when
/// the machine-wide payload is behind it. The cure needs `sudo`, so the command is printed, never
/// run.
pub(crate) fn host_toolchain_lines(toolchain: &HostToolchainEvidence) -> Vec<String> {
    let how = match toolchain.selection.as_str() {
        "developer_dir" => "DEVELOPER_DIR",
        "xcode_select" => "xcode-select",
        other => other,
    };
    let build = toolchain.build.as_ref().map(|build| format!(" ({build})")).unwrap_or_default();
    let mut lines = vec![format!("  toolchain {}{build} at {}, picked by {how}", toolchain.version, toolchain.path)];
    if let Some(skew) = &toolchain.payload_skew {
        lines.push(format!(
            "  simulator payload is {}, behind Xcode {}; another Xcode's first launch replaced it",
            skew.installed_version, toolchain.version
        ));
        lines.push(format!("  to put it back: {}", skew.repair_command));
    }
    lines
}

/// The Doctor's checks that did not pass, host-wide first and then per device. Passed checks stay
/// out: the verdict line already says the platform is ready.
pub(crate) fn readiness_check_lines(probe: &HostReadinessProbe) -> Vec<String> {
    fn line(check: &ReadinessCheck, indent: &str) -> String {
        let status = raw(&check.status);
        let message = check.diagnostic.as_ref().map_or_else(|| status.clone(), |found| found.message.clone());
        format!("{indent}{}: {status} — {message}", check.code)
    }
    let failed = |check: &&ReadinessCheck| check.status != ReadinessCheckStatus::Passed;
    let mut lines: Vec<String> = probe.host_checks.iter().filter(failed).map(|check| line(check, "  ")).collect();
    for device in &probe.physical_devices {
        let indent = format!("  {}: ", device.name);
        lines.extend(device.checks.iter().filter(failed).map(|check| line(check, &indent)));
    }
    lines
}

pub(crate) fn host_platform_lines(report: &HostReadinessReport) -> Vec<String> {
    let mut lines = Vec::new();
    for probe in &report.probes {
        let name = host_platform_name(probe.platform, Some(probe.environment));
        let code = || probe.diagnostic.as_ref().map_or("unknown", |found| found.code.as_str());
        lines.push(match probe.status {
            HostReadinessStatus::Ready => {
                format!("{name}: ready (available devices: {})", probe.available_device_count)
            }
            HostReadinessStatus::Blocked if probe.environment == DeviceEnvironment::Physical => {
                let message = probe.diagnostic.as_ref().map_or("no usable devices", |found| found.message.as_str());
                format!("{name}: {message} [{}]", code())
            }
            HostReadinessStatus::Blocked => format!("{name}: no usable devices"),
            HostReadinessStatus::Unavailable => format!("{name}: unavailable [{}]", code()),
            HostReadinessStatus::NotConfigured => match probe.setup_reason {
                Some(reason) => host_platform_setup_line(&HostPlatformSetup {
                    adapter_id: probe.adapter_id.clone(),
                    platform: probe.platform,
                    reason,
                }),
                None => format!("{name}: not configured"),
            },
        });
        lines.extend(probe.toolchain.iter().flat_map(host_toolchain_lines));
        lines.extend(readiness_check_lines(probe));
        lines.extend(probe.shell_frame_advisories.iter().map(shell_frame_advisory_line));
    }
    if report.configuration_required {
        lines.push(HOST_CONFIGURATION_REQUIRED_LINE.to_owned());
    }
    lines
}

#[async_trait]
impl TrailRun for DeviceShowCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.present_device(&selected).await?;
            let human = format!("Opened {} in Simulator.", result.device_id);
            output.success("device.show", &result, self.json, &human)
        }
        .await;
        output.finish("device.show", self.json, outcome)
    }
}

/// Prints the hold's events until the daemon releases it or the person asks to stop. Returns
/// whether this command already released the hold.
async fn consume_hold(
    hold: &mut CommandSessionHold,
    json: bool,
    environment: &dyn CommandEnvironment,
    output: &TrailCommandOutput<'_>,
) -> Operation<bool> {
    let events = &mut hold.events;
    let consume = async {
        let mut observed_release = false;
        while let Some(event) = events.next().await {
            let event = event?;
            output.hold_event(&event, json)?;
            observed_release |= matches!(event, SessionHoldEvent::Released { .. });
        }
        if observed_release {
            Ok(())
        } else {
            let mut error = TrailClientError::new(
                TrailClientErrorCode::DaemonUnavailable,
                "The Session hold event stream ended before release.",
            );
            error.retryable = true;
            Err(CommandError::from(error))
        }
    };
    tokio::pin!(consume);
    tokio::select! {
        finished = &mut consume => finished.map(|()| false),
        () = environment.wait_for_interrupt() => {
            hold.releaser.close().await?;
            consume.await?;
            Ok(true)
        }
    }
}

#[async_trait]
impl TrailRun for SessionHoldCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let mut hold =
                with_progress(environment, self.json, "Opening Session…", environment.open_session_hold(&selected))
                    .await?;
            match consume_hold(&mut hold, self.json, environment, &output).await {
                Ok(true) => Ok(()),
                Ok(false) => Ok(hold.releaser.close().await?),
                Err(error) => {
                    if let Err(cleanup) = hold.releaser.close().await {
                        output.cleanup_failure(&cleanup, "Session hold release");
                    }
                    Err(error)
                }
            }
        }
        .await;
        output.finish("session.hold", self.json, outcome)
    }
}
