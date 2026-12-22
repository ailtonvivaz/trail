use trail_args::{Arg, arguments};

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

