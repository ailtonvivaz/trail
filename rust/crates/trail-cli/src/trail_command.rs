use trail_args::{Arg, arg_enum, arguments};

use async_trait::async_trait;
use serde::Serialize;
use trail_client::{DaemonStatus, RunningDaemon};
use trail_client_models::HostReadinessReport;
use trail_logging::{Area, LogValue, Logger};

use crate::environment::CommandEnvironment;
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

#[async_trait]
impl TrailRun for DaemonStartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let daemon =
                with_progress(environment, self.json, "Starting daemon…", environment.ensure_daemon()).await?;
            let human = format!("Trail daemon is ready at {}.", daemon.endpoint);
            output.success("daemon.start", &daemon, self.json, &human)
        }
        .await;
        output.finish("daemon.start", self.json, outcome)
    }
}

impl DaemonStartCommand {
    pub fn command() -> Command {
        Command::new("start")
            .parses::<Self>()
    }
}

arguments! {
    pub struct DaemonStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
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

#[async_trait]
impl TrailRun for DaemonStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let mut payload =
                DaemonStatusOutput { state: "stopped", daemon: None, reason: None, host_readiness: None };
            let human = match environment.daemon_status().await? {
                DaemonStatus::Stopped => "Trail daemon is stopped.".to_owned(),
                DaemonStatus::Running(daemon) => {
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
                    let mut text = "Trail daemon is running.\n".to_owned();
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

impl DaemonStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .parses::<Self>()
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
        Command::new("health")
            .about("Show the health of each platform adapter of the running daemon.")
            .parses::<Self>()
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
        Command::new("stop")
            .parses::<Self>()
    }
}

pub struct DevicesCommand;

impl DevicesCommand {
    pub fn command() -> Command {
        Command::new("devices")
            .about("List, start, stop, restart, take over, use, release, forget and show devices; describe or download a device's 3D model; use and connect physical Android devices over Wi-Fi.")
            .subcommand(DevicesListCommand::command())
            .subcommand(DeviceStartCommand::command())
            .subcommand(DeviceStopCommand::command())
            .subcommand(DeviceRestartCommand::command())
            .subcommand(DeviceTakeOverCommand::command())
            .subcommand(DeviceControlCommand::command())
            .subcommand(DeviceUseCommand::command())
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
        Command::new("list")
            .about("List the discovered devices.")
            .parses::<Self>()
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
        Command::new("start")
            .about("Start (boot) a device.")
            .parses::<Self>()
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
        Command::new("stop")
            .about("Stop (shut down) a device.")
            .parses::<Self>()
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
        Command::new("restart")
            .about("Restart (reboot) a device.")
            .parses::<Self>()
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
            .about("Take a device over from another Trail on this Mac; ends that Trail's Session (needs --confirm).")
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
        Command::new("forget")
            .about("Forget a disconnected physical device: Trail stops listing it.")
            .parses::<Self>()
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
        Command::new("sessions")
            .parses::<Self>()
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
        Command::new("probe")
            .parses::<Self>()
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
        Command::new("hold")
            .parses::<Self>()
    }
}

