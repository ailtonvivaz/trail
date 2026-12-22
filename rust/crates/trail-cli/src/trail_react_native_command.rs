use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client_models::{ReactNativeInspectionState, ReactNativeStatus};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct ReactNativeCommand;

impl ReactNativeCommand {
    pub fn command() -> Command {
        Command::new("rn")
            .about("Inspect a React Native app's JavaScript through its Metro.")
            .subcommand(ReactNativeStatusCommand::command())
            .subcommand(ReactNativeConnectCommand::command())
    }
}

arguments! {
    pub struct ReactNativeStatusCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help("Application bundle identifier or package name."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ReactNativeStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Whether Trail can read the app's JavaScript through Metro, and why not when it cannot.")
            .discussion("Only HTTP to Metro: no debugger session is opened, so it never takes a slot from the\nReact Native DevTools you may have open. When connected, `trail network traffic start`\nreads the app's requests from its JavaScript instead of the proxy. `displaced`: another\ndebugger took an app that allows one at a time; `trail rn connect` lets Trail read it again.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ReactNativeConnectCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help("Application bundle identifier or package name."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ReactNativeConnectCommand {
    pub fn command() -> Command {
        Command::new("connect")
            .about("Let Trail read the app's JavaScript again after another debugger took it.")
            .discussion("A React Native that allows one debugger at a time (`displaced` in `trail rn status`) drops\nthe older session when a new one opens. Trail never takes the app back by itself; this\ndoes. The next read opens the session, and React Native then drops the other debugger\n(your DevTools shows it disconnected and can reconnect).")
            .parses::<Self>()
    }
}

pub(crate) fn react_native_status_description(status: &ReactNativeStatus) -> String {
    let app = &status.application_id;
    let metro = status.metro.as_deref().unwrap_or("?");
    match status.state {
        ReactNativeInspectionState::Connected => {
            let version = status
                .target
                .as_ref()
                .and_then(|target| target.react_native_version.as_ref())
                .map_or_else(|| "React Native".to_owned(), |version| format!("React Native {version}"));
            let target = status
                .target
                .as_ref()
                .map(|target| {
                    let device = target.device_name.as_ref().map(|name| format!(" ({name})")).unwrap_or_default();
                    format!("\nTarget: {}{device}", target.id)
                })
                .unwrap_or_default();
            format!("{app}: {version}, JavaScript readable through Metro at {metro}.{target}")
        }
        ReactNativeInspectionState::NoMetro => format!(
            "{app}: no Metro answered. Start it (`npx expo start` or `npx react-native start`) to read the app's JavaScript."
        ),
        ReactNativeInspectionState::TargetNotFound => format!(
            "{app}: Metro at {metro} has no target for this app on this device (release build, another app, or the app is not running)."
        ),
        ReactNativeInspectionState::AmbiguousTarget => {
            format!("{app}: more than one device matches in Metro at {metro}; Trail does not guess.")
        }
        ReactNativeInspectionState::Displaced => format!(
            "{app}: another debugger (React Native DevTools) took the app, which allows one at a time. Trail waits; `trail rn connect --app {app}` reads it again and drops the other debugger."
        ),
    }
}

#[async_trait]
impl TrailRun for ReactNativeStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let status = environment.react_native_status(&selected, &self.app).await?;
            output.success("rn.status", &status, self.json, &react_native_status_description(&status))
        }
        .await;
        output.finish("rn.status", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ReactNativeConnectCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let status = environment.reconnect_react_native(&selected, &self.app).await?;
            output.success("rn.connect", &status, self.json, &react_native_status_description(&status))
        }
        .await;
        output.finish("rn.connect", self.json, outcome)
    }
}
