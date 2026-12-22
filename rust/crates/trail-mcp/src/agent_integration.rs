//! The coding agents Trail installs its skill into and registers its MCP server with.

use std::collections::HashMap;
use std::fmt;
use std::path::{Component, Path, PathBuf};

use serde_json::Value;
use trail_logging::{Area, LogValue, Logger};

static DETECTION_LOG: Logger = Logger::new(Area::Mcp, "agent-detection");
static REGISTRATION_LOG: Logger = Logger::new(Area::Mcp, "agent-registration");

/// Environment variables of the person's shell, as the caller read them.
pub type Environment = HashMap<String, String>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TrailAgent {
    ClaudeCode,
    Codex,
}

impl TrailAgent {
    pub const ALL: [Self; 2] = [Self::ClaudeCode, Self::Codex];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ClaudeCode => "claude-code",
            Self::Codex => "codex",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|agent| agent.as_str() == raw)
    }

    /// The agent's own folder: `CLAUDE_CONFIG_DIR` / `CODEX_HOME` when set (an alias such as
    /// `claudio` runs Claude Code from another folder), else `~/.claude` / `~/.codex`.
    pub fn configuration_directory(self, home: &Path, environment: &Environment) -> PathBuf {
        match self {
            Self::ClaudeCode => directory(environment.get("CLAUDE_CONFIG_DIR"), home)
                .unwrap_or_else(|| home.join(".claude")),
            Self::Codex => directory(environment.get("CODEX_HOME"), home)
                .unwrap_or_else(|| home.join(".codex")),
        }
    }

    /// The folder the agent loads user skills from.
    pub fn skills_directory(self, home: &Path, environment: &Environment) -> PathBuf {
        self.configuration_directory(home, environment)
            .join("skills")
    }

    /// The file holding the agent's user-scope MCP servers.
    pub fn mcp_configuration(self, home: &Path, environment: &Environment) -> PathBuf {
        match self {
            // With CLAUDE_CONFIG_DIR, Claude Code keeps `.claude.json` inside that folder.
            Self::ClaudeCode => directory(environment.get("CLAUDE_CONFIG_DIR"), home).map_or_else(
                || home.join(".claude.json"),
                |folder| folder.join(".claude.json"),
            ),
            Self::Codex => self
                .configuration_directory(home, environment)
                .join("config.toml"),
        }
    }

    /// The command the agent installs (`claude`, `codex`).
    pub fn binary_name(self) -> &'static str {
        match self {
            Self::ClaudeCode => "claude",
            Self::Codex => "codex",
        }
    }

    /// Whether the agent is on this computer: its configuration folder exists (`CLAUDE_CONFIG_DIR` /
    /// `CODEX_HOME` respected), or its command is in a `PATH` folder, `/opt/homebrew/bin`,
    /// `/usr/local/bin` or `~/.local/bin`. Only the file system is read: no shell, and the agent is
    /// never run.
    pub fn is_detected(self, home: &Path, environment: &Environment) -> bool {
        if self.configuration_directory(home, environment).is_dir() {
            DETECTION_LOG.debug(
                "Agent detected by its folder",
                &[("agent", LogValue::public(self.as_str()))],
            );
            return true;
        }
        let path = environment.get("PATH").map(String::as_str).unwrap_or("");
        let mut folders: Vec<PathBuf> = std::env::split_paths(path).collect();
        folders.extend([
            PathBuf::from("/opt/homebrew/bin"),
            PathBuf::from("/usr/local/bin"),
            home.join(".local").join("bin"),
        ]);
        let binary = trail_host::process::executable_name(self.binary_name());
        let found = folders
            .iter()
            .any(|folder| !folder.as_os_str().is_empty() && folder.join(&binary).is_file());
        DETECTION_LOG.debug(
            "Agent detection by its command",
            &[
                ("agent", LogValue::public(self.as_str())),
                ("found", LogValue::public(found)),
            ],
        );
        found
    }
}

fn directory(value: Option<&String>, home: &Path) -> Option<PathBuf> {
    let value = value.filter(|value| !value.trim().is_empty())?;
    Some(if value == "~" {
        home.to_path_buf()
    } else if let Some(rest) = value.strip_prefix("~/") {
        home.join(rest)
    } else {
        PathBuf::from(value)
    })
}

/// The Trail MCP server registered in an agent's user configuration. Trail reads the agent's
/// configuration to report it and registers through the agent's own CLI (`claude mcp add`,
/// `codex mcp add`), never by rewriting the agent's files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RegistrationState {
    NotRegistered,
    /// Registered to start this Trail.
    Registered,
    /// Registered to start another command (another Trail install or build).
    RegisteredElsewhere(String),
    Unreadable(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RegistrationError {
    pub description: String,
}

impl fmt::Display for RegistrationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.description)
    }
}

impl std::error::Error for RegistrationError {}

/// Runs an agent CLI: arguments without the program name; returns the exit status and output.
pub type Runner<'a> = dyn Fn(&str, &[String]) -> std::io::Result<(i32, String)> + 'a;

pub const SERVER_NAME: &str = "trail";

pub fn state(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    trail_executable: &str,
) -> RegistrationState {
    match registered_command(agent, home, environment) {
        Err(error) => RegistrationState::Unreadable(error.description),
        Ok(None) => RegistrationState::NotRegistered,
        Ok(Some(command)) => {
            if same_executable(&command, trail_executable) {
                RegistrationState::Registered
            } else {
                RegistrationState::RegisteredElsewhere(command)
            }
        }
    }
}

/// The command the agent's `trail` server starts, as written in its configuration.
pub fn registered_command(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
) -> Result<Option<String>, RegistrationError> {
    let path = agent.mcp_configuration(home, environment);
    let unreadable = |error: &std::io::Error| {
        REGISTRATION_LOG.debug(
            "Agent configuration not read",
            &[("error", LogValue::error(error))],
        );
    };
    match agent {
        TrailAgent::ClaudeCode => {
            let data = match std::fs::read(&path) {
                Ok(data) => data,
                Err(error) => {
                    unreadable(&error);
                    return Ok(None);
                }
            };
            let not_object = || RegistrationError {
                description: format!("{} is not a JSON object", path.display()),
            };
            let root: Value = serde_json::from_slice(&data).map_err(|error| {
                REGISTRATION_LOG.debug(
                    "Agent configuration is not JSON",
                    &[("error", LogValue::error(&error))],
                );
                not_object()
            })?;
            let root = root.as_object().ok_or_else(not_object)?;
            Ok(root
                .get("mcpServers")
                .and_then(|servers| servers.get(SERVER_NAME))
                .and_then(|server| server.get("command"))
                .and_then(Value::as_str)
                .map(str::to_owned))
        }
        TrailAgent::Codex => match std::fs::read_to_string(&path) {
            Ok(text) => Ok(codex_command(&text)),
            Err(error) => {
                unreadable(&error);
                Ok(None)
            }
        },
    }
}

/// Whether two commands start the same file: links resolved on both sides, so a registration through
/// `~/.local/bin/trail` and one through the physical path both count for the Trail they lead to. A
/// command that is not an absolute path (`trail`, found on `PATH`) is compared as written.
pub fn same_executable(left: &str, right: &str) -> bool {
    if left == right {
        return true;
    }
    if !Path::new(left).is_absolute() || !Path::new(right).is_absolute() {
        return false;
    }
    resolving_links(left) == resolving_links(right)
}

fn resolving_links(path: &str) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|error| {
        REGISTRATION_LOG.debug(
            "Command path not resolved",
            &[("error", LogValue::error(&error))],
        );
        Path::new(path)
            .components()
            .filter(|component| *component != Component::CurDir)
            .collect()
    })
}

/// Registers `trail_executable mcp` as the agent's `trail` server (user scope), replacing a `trail`
/// entry that starts something else.
pub fn register(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    trail_executable: &str,
    run: &Runner<'_>,
) -> Result<RegistrationState, RegistrationError> {
    let current = state(agent, home, environment, trail_executable);
    // Registered through this Trail but by another path (the physical one, which a package upgrade
    // moves): rewrite it to the stable path so it keeps working after an update.
    let written = match registered_command(agent, home, environment) {
        Ok(command) => command,
        Err(error) => {
            // Unreadable config: registered again below, as for any other path.
            REGISTRATION_LOG.debug(
                "Agent MCP registration could not be read",
                &[
                    ("agent", LogValue::private(agent.as_str())),
                    ("reason", LogValue::private(&error)),
                ],
            );
            None
        }
    };
    if current == RegistrationState::Registered && written.as_deref() == Some(trail_executable) {
        return Ok(RegistrationState::Registered);
    }
    if matches!(
        current,
        RegistrationState::Registered | RegistrationState::RegisteredElsewhere(_)
    ) {
        invoke(agent, remove_arguments(agent), run)?;
    }
    invoke(agent, add_arguments(agent, trail_executable), run)?;
    Ok(state(agent, home, environment, trail_executable))
}

pub fn unregister(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    trail_executable: &str,
    run: &Runner<'_>,
) -> Result<RegistrationState, RegistrationError> {
    if matches!(
        state(agent, home, environment, trail_executable),
        RegistrationState::Registered | RegistrationState::RegisteredElsewhere(_)
    ) {
        invoke(agent, remove_arguments(agent), run)?;
    }
    Ok(state(agent, home, environment, trail_executable))
}

/// The command a person can run when Trail cannot run the agent's CLI.
pub fn manual_command(agent: TrailAgent, trail_executable: &str) -> String {
    std::iter::once(agent.binary_name().to_owned())
        .chain(add_arguments(agent, trail_executable))
        .map(|argument| {
            if argument.contains(' ') {
                format!("'{argument}'")
            } else {
                argument
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

pub fn add_arguments(agent: TrailAgent, trail_executable: &str) -> Vec<String> {
    let arguments: &[&str] = match agent {
        TrailAgent::ClaudeCode => &[
            "mcp",
            "add",
            "--scope",
            "user",
            SERVER_NAME,
            "--",
            trail_executable,
            "mcp",
        ],
        TrailAgent::Codex => &["mcp", "add", SERVER_NAME, "--", trail_executable, "mcp"],
    };
    arguments
        .iter()
        .map(|argument| (*argument).to_owned())
        .collect()
}

pub fn remove_arguments(agent: TrailAgent) -> Vec<String> {
    let arguments: &[&str] = match agent {
        TrailAgent::ClaudeCode => &["mcp", "remove", "--scope", "user", SERVER_NAME],
        TrailAgent::Codex => &["mcp", "remove", SERVER_NAME],
    };
    arguments
        .iter()
        .map(|argument| (*argument).to_owned())
        .collect()
}

fn invoke(
    agent: TrailAgent,
    arguments: Vec<String>,
    run: &Runner<'_>,
) -> Result<(), RegistrationError> {
    let program = agent.binary_name();
    let (status, output) = run(program, &arguments).map_err(|error| RegistrationError {
        description: format!("Could not run {program}: {error}"),
    })?;
    if status == 0 {
        return Ok(());
    }
    let output = output.trim();
    let suffix = if output.is_empty() {
        String::new()
    } else {
        format!(": {output}")
    };
    Err(RegistrationError {
        description: format!(
            "{program} {} failed ({status}){suffix}",
            arguments.join(" ")
        ),
    })
}

/// `command` of the `[mcp_servers.trail]` table in Codex's `config.toml`.
pub fn codex_command(text: &str) -> Option<String> {
    let table = format!("[mcp_servers.{SERVER_NAME}]");
    let mut in_table = false;
    for raw_line in text.split('\n') {
        let line = raw_line.trim();
        if line.starts_with('[') {
            in_table = line == table;
            continue;
        }
        if !in_table || !line.starts_with("command") {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if key.trim() != "command" {
            continue;
        }
        let value = value.trim();
        let quote = value
            .chars()
            .next()
            .filter(|quote| matches!(quote, '"' | '\''))?;
        if value.len() < 2 || !value.ends_with(quote) {
            return None;
        }
        return Some(value[1..value.len() - 1].to_owned());
    }
    None
}

/// Runs the agent's CLI found on `PATH`.
pub fn run_agent_cli(program: &str, arguments: &[String]) -> std::io::Result<(i32, String)> {
    let output = std::process::Command::new(program)
        .args(arguments)
        .output()?;
    let mut text = String::from_utf8_lossy(&output.stdout).into_owned();
    text.push_str(&String::from_utf8_lossy(&output.stderr));
    Ok((output.status.code().unwrap_or(-1), text))
}
