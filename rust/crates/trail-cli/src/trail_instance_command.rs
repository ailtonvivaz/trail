use crate::environment::CommandEnvironment;
use crate::*;
use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_base::this_host;
use trail_client::TrailCallConfirmation;

pub struct InstanceCommand;

impl InstanceCommand {
    pub fn command() -> Command {
        Command::new("instance")
            .about("Run one local app build with appsim or apksim.")
            .subcommand(
                Command::new("open")
                    .about("Open a trusted build in a temporary local app instance.")
                    .parses::<InstanceOpen>(),
            )
            .subcommand(Command::new("list").about("List local app instances.").parses::<InstanceList>())
            .subcommand(
                Command::new("show")
                    .about("Show an app instance and its supported operations.")
                    .parses::<InstanceShow>(),
            )
            .subcommand(
                Command::new("discard")
                    .about("Stop an app instance and delete its temporary data.")
                    .parses::<InstanceDiscard>(),
            )
    }
}

arguments! {
    pub struct InstanceOpen {
        build: String = Arg::option().help("Path to an iOS Simulator .app or Android .apk."),
        device_sound: Option<CaptureSwitch> = Arg::option().help("Override video sound (on or off). On iOS, turn on at launch to buffer supported audio in memory for videos and live playback."),
        loopback_port: Option<i64> = Arg::option().help(concat!("Allow this local TCP port (1–65535). Every other port of ", this_host!(), " stays blocked.")),
        offline: Option<CaptureSwitch> = Arg::option().help("on|off: open the app without internet or local network access. Android apps are online by default. iOS apps are always offline and refuse off."),
        foldable: bool = Arg::flag().help("Use a foldable phone with an Android build."),
        metro: bool = Arg::flag().help("Load and inspect iOS development JavaScript from a trusted Metro server on --loopback-port."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for InstanceOpen {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "instance.open";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let path = standardized_path(&self.build, &environment.current_directory());
            let build = path.to_str().ok_or_else(|| {
                trail_client::TrailClientError::new(
                    trail_client::TrailClientErrorCode::InvalidArgument,
                    "The build path must be valid UTF-8.",
                )
            })?;
            let sound = self.device_sound.map(|value| value == CaptureSwitch::On);
            let options = trail_client_models::TrailInstanceOptions {
                loopback_port: self.loopback_port,
                device_sound: sound,
                metro: self.metro,
                foldable: self.foldable,
                offline: self.offline.map(|value| value == CaptureSwitch::On),
            };
            let result = environment.open_instance(build, options).await?;
            output.success(COMMAND, &result, self.json, &result.instance.summary())
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct InstanceList {

        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for InstanceList {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "instance.list";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.instances().await?;
            output.success(COMMAND, &result, self.json, &result.summary())
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct InstanceShow {
        device: String = Arg::option().help("Device ID from instance list."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for InstanceShow {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "instance.show";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.instance(&self.device).await?;
            output.success(
                COMMAND,
                &result,
                self.json,
                &format!("{}\nOperations: {}", result.instance.summary(), result.instance.operations.join(", ")),
            )
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

arguments! {
    pub struct InstanceDiscard {
        device: String = Arg::option().help("Device ID from instance list."),
        confirmation: TrailConfirmationOptions,
        json: bool = Arg::flag().help(help::JSON),
    }
}

#[async_trait]
impl TrailRun for InstanceDiscard {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "instance.discard";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result =
                TrailCallConfirmation::confirmed(self.confirmation.confirm, environment.discard_instance(&self.device))
                    .await?;
            output.success(COMMAND, &result, self.json, &format!("Discarded {}.", self.device))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
