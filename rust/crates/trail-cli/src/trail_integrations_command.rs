use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client::installation::{TrailCommandLink, TrailStableExecutable};
use trail_logging::{Area, LogValue, Logger};
use trail_mcp::agent_integration::{self, RegistrationState, TrailAgent};
use trail_mcp::skill::{self, installation};

use crate::environment::CommandEnvironment;
use crate::*;

static LOG: Logger = Logger::new(Area::Cli, "integrations");

/// Puts Trail in the user's coding agents: the Trail skills in their skills folder and the Trail
/// MCP server in their configuration.
pub struct IntegrationsCommand;

impl IntegrationsCommand {
    pub fn command() -> Command {
        Command::new("integrations")
            .about("Install Trail skills and register the Trail MCP server in Claude Code and Codex.")
            .subcommand(IntegrationsStatusCommand::command())
            .subcommand(IntegrationsInstallSkillCommand::command())
            .subcommand(IntegrationsConnectCommand::command())
            .subcommand(IntegrationsToolsetsCommand::command())
            .default_subcommand("status")
    }
}

arguments! {
    pub struct IntegrationsStatusCommand {}
}

impl IntegrationsStatusCommand {
    pub fn command() -> Command {
        Command::new("status")
            .about("Show whether each agent is detected and whether the Trail skills and MCP server are in it.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct IntegrationsInstallSkillCommand {
        agent: String = Arg::argument().help("claude-code, codex, or all."),
        remove: bool = Arg::flag().help("Remove the Trail skills."),
        force: bool = Arg::flag().help("Replace a skill folder or link Trail didn't create. It is deleted, with no backup."),
    }
}

impl IntegrationsInstallSkillCommand {
    pub fn command() -> Command {
        Command::new("install-skill")
            .about("Install or update Trail skills for Claude Code, Codex, or both. Trail's own skills are replaced in place.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct IntegrationsConnectCommand {
        agent: String = Arg::argument().help("claude-code, codex, or all."),
        remove: bool = Arg::flag().help("Unregister Trail's MCP server instead."),
    }
}

impl IntegrationsConnectCommand {
    pub fn command() -> Command {
        Command::new("connect")
            .about("Register this Trail's MCP server in an agent (claude-code, codex, or all) through its CLI.")
            .parses::<Self>()
    }
}

/// The `trail` an agent should start, after installing the command link when it is missing.
fn trail_executable_ensuring_link() -> TrailStableExecutable {
    let link = TrailCommandLink::current();
    let invoked = std::env::current_exe().ok();
    let current = invoked.as_deref().map(|path| {
        trail_host::paths::canonicalize(path).unwrap_or_else(|error| {
            LOG.debug("The running executable was not resolved.", &[("error", LogValue::private(&error))]);
            path.to_path_buf()
        })
    });
    TrailStableExecutable::ensure_command_link(&link, invoked.as_deref(), current.as_deref())
}

fn agents(name: &str) -> Result<Vec<TrailAgent>, CommandFailure> {
    if name == "all" {
        return Ok(TrailAgent::ALL.to_vec());
    }
    TrailAgent::from_raw(name)
        .map(|agent| vec![agent])
        .ok_or_else(|| CommandFailure::Usage(format!("Unknown agent '{name}'. Agents: claude-code, codex, all.")))
}

fn describe_skill(state: &installation::State) -> String {
    match state {
        installation::State::NotInstalled => "not installed".to_owned(),
        installation::State::Installed => "installed".to_owned(),
        installation::State::Outdated => "outdated (run install-skill to update)".to_owned(),
        installation::State::Foreign(what) => format!("conflict ({what})"),
    }
}

fn display_command(command: &str) -> String {
    command.chars().filter(|character| !character.is_control()).collect()
}

fn describe_registration(state: &RegistrationState, registered: Option<&str>) -> String {
    match state {
        RegistrationState::NotRegistered => "not registered".to_owned(),
        RegistrationState::Registered => registered
            .map_or_else(|| "registered".to_owned(), |command| format!("registered to {}", display_command(command))),
        RegistrationState::RegisteredElsewhere(command) => {
            format!("registered to {} (connect points it here)", display_command(command))
        }
        RegistrationState::Customized => "custom settings (manage the trail server in the agent)".to_owned(),
        RegistrationState::Unreadable(reason) => format!("unknown: {reason}"),
    }
}

#[async_trait]
impl TrailRun for IntegrationsStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        // `CLAUDE_CONFIG_DIR` and `CODEX_HOME` pick the agent folder, as they do for the agents.
        let host = TrailCommandLink::current();
        let files = skill::files();
        let executable = TrailStableExecutable::current().path;
        for agent in TrailAgent::ALL {
            let skill_state = installation::state(agent, &host.home, &host.environment, &files);
            let (registration, command) = agent_integration::status(agent, &host.home, &host.environment, &executable);
            let folder = agent.configuration_directory(&host.home, &host.environment);
            environment.write_standard_output(&format!(
                "{} ({})\n  detected  {}\n  skill  {}\n  mcp    {}\n",
                agent.as_str(),
                folder.display(),
                agent.is_detected(&host.home, &host.environment),
                describe_skill(&skill_state),
                describe_registration(&registration, command.as_deref())
            ));
        }
        Ok(())
    }
}

#[async_trait]
impl TrailRun for IntegrationsInstallSkillCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let host = TrailCommandLink::current();
        let files = skill::files();
        for agent in agents(&self.agent)? {
            let changed = if self.remove {
                installation::remove(agent, &host.home, &host.environment)
            } else {
                installation::install(agent, &host.home, &host.environment, self.force, &files)
            };
            let state =
                changed.map_err(|error| CommandFailure::Usage(format!("{}: {}", agent.as_str(), error.description)))?;
            let path = installation::directory(agent, &host.home, &host.environment);
            environment.write_standard_output(&format!(
                "{}: skill {} ({})\n",
                agent.as_str(),
                describe_skill(&state),
                path.display()
            ));
        }
        Ok(())
    }
}

#[async_trait]
impl TrailRun for IntegrationsConnectCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let agents = agents(&self.agent)?;
        let host = TrailCommandLink::current();
        let current = TrailStableExecutable::current();
        // Check both agents before creating a link or changing the first registration.
        for &agent in &agents {
            let _ = agent_integration::check_change(agent, &host.home, &host.environment, &current.path, self.remove)
                .map_err(|error| CommandFailure::Usage(format!("{}: {}", agent.as_str(), error.description)))?;
        }
        // Connecting is the first reason an agent needs `trail` on a path that stays: install the
        // command link when it is missing (removing a registration changes nothing on disk).
        let stable = if self.remove { current } else { trail_executable_ensuring_link() };
        let executable = stable.path;
        if let Some(warning) = stable.warning.filter(|_| !self.remove) {
            environment.write_standard_error(&format!("warning: {warning}\n"));
        }
        for agent in agents {
            // The terminal link can move between selecting it and calling an agent.
            if !host
                .executable
                .as_deref()
                .and_then(|path| path.to_str())
                .is_some_and(|running| agent_integration::same_executable(running, &executable))
            {
                return Err(CommandFailure::Usage(
                    "Could not verify this copy of Trail. Check `trail cli status` and try again.".to_owned(),
                ));
            }
            let change = if self.remove { agent_integration::unregister } else { agent_integration::register };
            let state = change(agent, &host.home, &host.environment, &executable, &agent_integration::run_agent_cli)
                .map_err(|error| CommandFailure::Usage(format!("{}: {}", agent.as_str(), error.description)))?;
            environment.write_standard_output(&format!(
                "{}: mcp {}\n",
                agent.as_str(),
                describe_registration(&state, None)
            ));
        }
        Ok(())
    }
}
