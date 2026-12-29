use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_base::this_host;
use trail_client_models::TrailWebMirrorStatus;

use crate::environment::CommandEnvironment;
use crate::*;

/// `trail web …`: the mirror page for this computer's browsers. The same state and changes as the
/// MCP's `get_web`/`set_web`.
pub struct WebCommand;

impl WebCommand {
    pub fn command() -> Command {
        Command::new("web")
            .about(concat!("Mirror and control devices in a browser on ", this_host!(), "."))
            .discussion(concat!(
                "Starting it serves a page at http://127.0.0.1:7413/ (the next free port when that one is taken). It opens without a password and only on ",
                this_host!(),
                ": other computers cannot reach it. Off until you start it; it stays on after a restart."
            ))
            .subcommand(WebStartCommand::command())
            .subcommand(WebStatusCommand::command())
            .subcommand(WebStopCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct WebStartCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl WebStartCommand {
    pub fn command() -> Command {
        Command::new("start").about("Serve the page and print its address.").parses::<Self>()
    }
}

arguments! {
    pub struct WebStatusCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl WebStatusCommand {
    pub fn command() -> Command {
        Command::new("status").about("Whether the page is on, and its address.").parses::<Self>()
    }
}

arguments! {
    pub struct WebStopCommand {
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl WebStopCommand {
    pub fn command() -> Command {
        Command::new("stop").about("Stop serving the page and close the ones that are open.").parses::<Self>()
    }
}

fn web_description(status: &TrailWebMirrorStatus) -> String {
    match (&status.url, status.enabled) {
        (Some(url), _) => format!("Web mirror: on\n{url}"),
        (None, true) => {
            format!("Web mirror: on, but port {} is in use. Run `trail web start` to use another one.", status.port)
        }
        (None, false) => "Web mirror: off. Start it with `trail web start`.".to_owned(),
    }
}

async fn run_web(
    change: Option<bool>,
    command: &'static str,
    json: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let status = match change {
            Some(enabled) => environment.change_web_mirror(enabled).await?,
            None => environment.web_mirror().await?,
        };
        output.success(command, &status, json, &web_description(&status))
    }
    .await;
    output.finish(command, json, outcome)
}

#[async_trait]
impl TrailRun for WebStartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_web(Some(true), "web.start", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for WebStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_web(None, "web.status", self.json, environment).await
    }
}

#[async_trait]
impl TrailRun for WebStopCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_web(Some(false), "web.stop", self.json, environment).await
    }
}
