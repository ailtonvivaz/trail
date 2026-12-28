//! The coding agents Trail installs its skill into and registers its MCP server with.

use std::collections::HashMap;
use std::fmt;
use std::path::{Component, Path, PathBuf};

use serde_json::Value;
use trail_client::installation::NativeInstallation;
use trail_host::process::{executable_name, is_executable_file};
use trail_logging::{Area, LogValue, Logger};

static DETECTION_LOG: Logger = Logger::new(Area::Mcp, "agent-detection");
static REGISTRATION_LOG: Logger = Logger::new(Area::Mcp, "agent-registration");

/// Environment variables of the person's shell, as the caller read them.
pub type Environment = HashMap<String, String>;

fn variable<'a>(environment: &'a Environment, key: &str) -> Option<&'a String> {
    if cfg!(windows) {
        environment.iter().find(|(name, _)| name.eq_ignore_ascii_case(key)).map(|(_, value)| value)
    } else {
        environment.get(key)
    }
}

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
            Self::ClaudeCode => {
                directory(variable(environment, "CLAUDE_CONFIG_DIR"), home).unwrap_or_else(|| home.join(".claude"))
            }
            Self::Codex => directory(variable(environment, "CODEX_HOME"), home).unwrap_or_else(|| home.join(".codex")),
        }
    }

    /// The folder the agent loads user skills from.
    pub fn skills_directory(self, home: &Path, environment: &Environment) -> PathBuf {
        self.configuration_directory(home, environment).join("skills")
    }

    /// The file holding the agent's user-scope MCP servers.
    pub fn mcp_configuration(self, home: &Path, environment: &Environment) -> PathBuf {
        match self {
            // With CLAUDE_CONFIG_DIR, Claude Code keeps `.claude.json` inside that folder.
            Self::ClaudeCode => directory(variable(environment, "CLAUDE_CONFIG_DIR"), home)
                .map_or_else(|| home.join(".claude.json"), |folder| folder.join(".claude.json")),
            Self::Codex => self.configuration_directory(home, environment).join("config.toml"),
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
            DETECTION_LOG.debug("Agent detected by its folder", &[("agent", LogValue::public(self.as_str()))]);
            return true;
        }
        let path = variable(environment, "PATH").map(String::as_str).unwrap_or("");
        let mut folders: Vec<PathBuf> = std::env::split_paths(path).collect();
        folders.extend([
            PathBuf::from("/opt/homebrew/bin"),
            PathBuf::from("/usr/local/bin"),
            home.join(".local").join("bin"),
        ]);
        let binary = executable_name(self.binary_name());
        let found =
            folders.iter().any(|folder| !folder.as_os_str().is_empty() && is_executable_file(&folder.join(&binary)));
        DETECTION_LOG.debug(
            "Agent detection by its command",
            &[("agent", LogValue::public(self.as_str())), ("found", LogValue::public(found))],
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
    /// The agent has settings Trail cannot reproduce through its CLI.
    Customized,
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

#[derive(Debug, PartialEq, Eq)]
enum Registration {
    Absent,
    Standard(String),
    Customized(Option<String>),
}

impl Registration {
    fn classify(command: Option<String>, standard_options: bool) -> Self {
        match command {
            Some(command) if standard_options && is_trail_command(&command) => Self::Standard(command),
            command => Self::Customized(command),
        }
    }

    fn command(self) -> Option<String> {
        match self {
            Self::Absent => None,
            Self::Standard(command) => Some(command),
            Self::Customized(command) => command,
        }
    }

    fn standard(self, agent: TrailAgent) -> Result<Option<String>, RegistrationError> {
        match self {
            Self::Absent => Ok(None),
            Self::Standard(command) => Ok(Some(command)),
            Self::Customized(_) => Err(RegistrationError {
                description: format!(
                    "The trail MCP server has custom settings. Manage it with {} to keep those settings.",
                    agent.binary_name()
                ),
            }),
        }
    }
}

fn is_trail_command(command: &str) -> bool {
    let name = executable_name(SERVER_NAME);
    let path = Path::new(command);
    command == SERVER_NAME
        || command == name
        || (path.is_absolute() && path.file_name().is_some_and(|file| file == name.as_str()))
}

pub fn state(agent: TrailAgent, home: &Path, environment: &Environment, trail_executable: &str) -> RegistrationState {
    status(agent, home, environment, trail_executable).0
}

/// Read once so the displayed command and the registration state come from the same file.
/// Only a standard entry can be shown without exposing custom configuration.
pub fn status(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    trail_executable: &str,
) -> (RegistrationState, Option<String>) {
    match registration(agent, home, environment) {
        Err(error) => (RegistrationState::Unreadable(error.description), None),
        Ok(Registration::Absent) => (RegistrationState::NotRegistered, None),
        Ok(Registration::Customized(_)) => (RegistrationState::Customized, None),
        Ok(Registration::Standard(command)) => {
            if same_executable(&command, trail_executable) {
                (RegistrationState::Registered, Some(command))
            } else {
                (RegistrationState::RegisteredElsewhere(command.clone()), Some(command))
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
    Ok(registration(agent, home, environment)?.command())
}

fn registration(agent: TrailAgent, home: &Path, environment: &Environment) -> Result<Registration, RegistrationError> {
    let path = agent.mcp_configuration(home, environment);
    let text = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound && !path.is_symlink() => {
            REGISTRATION_LOG.debug("Agent configuration not found", &[("error", LogValue::error(&error))]);
            return Ok(Registration::Absent);
        }
        Err(error) => {
            return Err(RegistrationError { description: format!("Could not read {}: {error}", path.display()) });
        }
    };
    match agent {
        TrailAgent::ClaudeCode => {
            let invalid =
                || RegistrationError { description: format!("Check the MCP configuration in {}.", path.display()) };
            let root: Value = serde_json::from_str(&text).map_err(|error| {
                REGISTRATION_LOG.debug("Agent configuration is not JSON", &[("error", LogValue::error(&error))]);
                invalid()
            })?;
            let Some(servers) = root.as_object().ok_or_else(invalid)?.get("mcpServers") else {
                return Ok(Registration::Absent);
            };
            let Some(server) = servers.as_object().ok_or_else(invalid)?.get(SERVER_NAME) else {
                return Ok(Registration::Absent);
            };
            let server = server.as_object().ok_or_else(invalid)?;
            let command = server.get("command").and_then(Value::as_str).map(str::to_owned);
            let standard = server.get("args").is_some_and(|args| *args == serde_json::json!(["mcp"]))
                && server.get("type").is_none_or(|kind| kind == "stdio")
                && server.get("env").is_none_or(|env| env.as_object().is_some_and(|values| values.is_empty()))
                && server.keys().all(|key| matches!(key.as_str(), "command" | "args" | "type" | "env"));
            Ok(Registration::classify(command, standard))
        }
        TrailAgent::Codex => Ok(codex_registration(&text)),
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
    let left = resolving_links(left);
    let right = resolving_links(right);
    // On Windows the stable launcher is a separate executable. Only a verified receipt
    // makes it equivalent to the selected payload. Older generations remain distinct.
    left == right
        || (cfg!(windows)
            && NativeInstallation::for_executable(&left)
                .is_some_and(|installation| right == installation.launcher() || right == installation.command()))
}

fn resolving_links(path: &str) -> PathBuf {
    trail_host::paths::canonicalize(path).unwrap_or_else(|error| {
        REGISTRATION_LOG.debug("Command path not resolved", &[("error", LogValue::error(&error))]);
        Path::new(path).components().filter(|component| *component != Component::CurDir).collect()
    })
}

/// Keep a stable alias that already starts this Trail. A physical path can still move to a
/// stable link or launcher even when both paths currently select the same generation.
fn keep_registration(written: &str, target: &str) -> bool {
    if written == target {
        return true;
    }
    if !same_executable(written, target) {
        return false;
    }
    let path = Path::new(written);
    path.is_symlink()
        || (cfg!(windows)
            && NativeInstallation::for_executable(path)
                .is_some_and(|installation| installation.launcher() == resolving_links(written)))
}

/// Preflight every requested agent before a batch change. The writer checks again before
/// touching an entry so a custom registration added in the meantime is protected too.
pub fn check_change(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    trail_executable: &str,
    remove: bool,
) -> Result<Option<String>, RegistrationError> {
    let previous = registration(agent, home, environment)?.standard(agent)?;
    if remove
        && let Some(command) = &previous
        && !same_executable(command, trail_executable)
    {
        return Err(RegistrationError {
            description: format!(
                "The MCP server uses {command}. Remove it with that copy of Trail or with {}.",
                agent.binary_name()
            ),
        });
    }
    Ok(previous)
}

/// Explicitly connects this Trail. Only the standard entry can be reproduced by the agent's CLI.
pub fn register(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    trail_executable: &str,
    run: &Runner<'_>,
) -> Result<RegistrationState, RegistrationError> {
    let read = || registration(agent, home, environment);
    let previous = check_change(agent, home, environment, trail_executable, false)?;
    let target = validated_target(trail_executable)?;
    if previous.as_deref().is_some_and(|written| keep_registration(written, trail_executable)) {
        return Ok(RegistrationState::Registered);
    }

    let add = |command: &str| -> Result<(), RegistrationError> {
        if read()? != Registration::Absent {
            return Err(registration_changed());
        }
        if command == trail_executable && validated_target(command)? != target {
            return Err(registration_changed());
        }
        invoke(agent, add_arguments(agent, command), run)?;
        if read()? != Registration::Standard(command.to_owned()) {
            return Err(registration_changed());
        }
        Ok(())
    };
    if let Some(previous) = previous {
        // An update may have changed the link or the agent's entry while we were resolving it.
        if read()? != Registration::Standard(previous.clone()) {
            return Err(registration_changed());
        }
        let replace = || {
            invoke(agent, remove_arguments(agent), run)?;
            add(trail_executable)
        };
        if let Err(error) = replace() {
            // A failed command may still have written the file. Restore only an empty slot.
            let recovery = match read() {
                Ok(Registration::Absent) => match add(&previous) {
                    Ok(()) => "The previous MCP server was restored.".to_owned(),
                    Err(reason) => format!("Could not restore the previous MCP server. {reason}"),
                },
                Ok(Registration::Standard(command)) if command == previous => {
                    "The previous MCP server is unchanged.".to_owned()
                }
                Ok(_) => "The MCP server changed. Check the agent’s settings before trying again.".to_owned(),
                Err(reason) => format!("Could not verify the MCP server. {reason}"),
            };
            return Err(RegistrationError { description: format!("{error} {recovery}") });
        }
    } else {
        add(trail_executable)?;
    }
    Ok(RegistrationState::Registered)
}

fn validated_target(command: &str) -> Result<PathBuf, RegistrationError> {
    let path = Path::new(command);
    if !path.is_absolute() || !is_trail_command(command) || !is_executable_file(path) {
        return Err(RegistrationError {
            description: format!("Check that {command} is an absolute path to the Trail executable."),
        });
    }
    trail_host::paths::canonicalize(path)
        .map_err(|error| RegistrationError { description: format!("Could not resolve {command}: {error}") })
}

fn registration_changed() -> RegistrationError {
    RegistrationError {
        description: "The MCP server or executable changed. Check `trail integrations status` and try again."
            .to_owned(),
    }
}

pub fn unregister(
    agent: TrailAgent,
    home: &Path,
    environment: &Environment,
    trail_executable: &str,
    run: &Runner<'_>,
) -> Result<RegistrationState, RegistrationError> {
    let read = || registration(agent, home, environment);
    let Some(command) = check_change(agent, home, environment, trail_executable, true)? else {
        return Ok(RegistrationState::NotRegistered);
    };
    if read()? != Registration::Standard(command) {
        return Err(registration_changed());
    }
    invoke(agent, remove_arguments(agent), run)?;
    if read()? != Registration::Absent {
        return Err(registration_changed());
    }
    Ok(RegistrationState::NotRegistered)
}

/// The command a person can run when Trail cannot run the agent's CLI.
pub fn manual_command(agent: TrailAgent, trail_executable: &str) -> String {
    std::iter::once(agent.binary_name().to_owned())
        .chain(add_arguments(agent, trail_executable))
        .map(|argument| if argument.contains(' ') { format!("'{argument}'") } else { argument })
        .collect::<Vec<_>>()
        .join(" ")
}

pub fn add_arguments(agent: TrailAgent, trail_executable: &str) -> Vec<String> {
    let arguments: &[&str] = match agent {
        TrailAgent::ClaudeCode => &["mcp", "add", "--scope", "user", SERVER_NAME, "--", trail_executable, "mcp"],
        TrailAgent::Codex => &["mcp", "add", SERVER_NAME, "--", trail_executable, "mcp"],
    };
    arguments.iter().map(|argument| (*argument).to_owned()).collect()
}

pub fn remove_arguments(agent: TrailAgent) -> Vec<String> {
    let arguments: &[&str] = match agent {
        TrailAgent::ClaudeCode => &["mcp", "remove", "--scope", "user", SERVER_NAME],
        TrailAgent::Codex => &["mcp", "remove", SERVER_NAME],
    };
    arguments.iter().map(|argument| (*argument).to_owned()).collect()
}

fn invoke(agent: TrailAgent, arguments: Vec<String>, run: &Runner<'_>) -> Result<(), RegistrationError> {
    let program = agent.binary_name();
    let (status, output) = run(program, &arguments).map_err(|error| RegistrationError {
        description: format!("Could not run {program}: {error}. Check that {program} is on PATH."),
    })?;
    if status == 0 {
        return Ok(());
    }
    let output = output.trim();
    let suffix = if output.is_empty() { String::new() } else { format!(": {output}") };
    Err(RegistrationError { description: format!("{program} {} failed ({status}){suffix}", arguments.join(" ")) })
}

/// `command` of the `[mcp_servers.trail]` table in Codex's `config.toml`.
pub fn codex_command(text: &str) -> Option<String> {
    codex_registration(text).command()
}

/// Recognize the two fields emitted by `codex mcp add`. An inline table, dotted key,
/// nested environment or ambiguous table must never look like an empty slot.
fn codex_registration(text: &str) -> Registration {
    let mut found = false;
    let mut in_table = false;
    let mut in_servers = false;
    let mut command = None;
    let mut mcp_args = false;
    let mut custom = false;
    for line in text.trim_start_matches('\u{feff}').lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        // Table-like lines inside a multiline string cannot be trusted as registration data.
        if line.contains("\"\"\"") || line.contains("'''") {
            return Registration::Customized(None);
        }
        if line.starts_with('[') {
            let header = line.split('#').next().unwrap_or_default().replace([' ', '\t', '"', '\'', '[', ']'], "");
            in_servers = header == "mcp_servers";
            in_table = header == "mcp_servers.trail";
            if in_table {
                custom |= found || line != "[mcp_servers.trail]";
                found = true;
            } else if header.starts_with("mcp_servers.trail.")
                || (header.starts_with("mcp_servers.") && header.contains('\\'))
                || header.split('.').next().is_some_and(|key| key.contains('\\'))
            {
                custom = true;
            }
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            custom |= in_table;
            continue;
        };
        if !in_table {
            let key = key.replace([' ', '\t', '"', '\''], "");
            if key == "mcp_servers"
                || key == "mcp_servers.trail"
                || key.starts_with("mcp_servers.trail.")
                || (key.starts_with("mcp_servers.") && key.contains('\\'))
                || key.split('.').next().is_some_and(|key| key.contains('\\'))
                || (in_servers && (key == "trail" || key.starts_with("trail.") || key.contains('\\')))
            {
                custom = true;
            }
            continue;
        }
        let value = value.trim();
        match key.trim() {
            "command" if command.is_none() => {
                command = codex_string(value);
                custom |= command.is_none();
            }
            "args" if !mcp_args => {
                mcp_args = value
                    .strip_prefix('[')
                    .and_then(|args| args.strip_suffix(']'))
                    .is_some_and(|args| matches!(args.trim(), "\"mcp\"" | "'mcp'"));
                custom |= !mcp_args;
            }
            _ => custom = true,
        }
    }
    if !found && !custom {
        return Registration::Absent;
    }
    Registration::classify(command, !custom && mcp_args)
}

fn codex_string(value: &str) -> Option<String> {
    if let Some(literal) = value.strip_prefix('\'') {
        return literal.strip_suffix('\'').filter(|text| !text.contains('\'')).map(str::to_owned);
    }
    // Codex escapes the backslashes of Windows paths in double-quoted strings.
    match serde_json::from_str::<String>(value) {
        Ok(command) => Some(command),
        Err(error) => {
            REGISTRATION_LOG.debug("Cannot read the Codex MCP command", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

/// Runs the agent's CLI found on `PATH`.
pub fn run_agent_cli(program: &str, arguments: &[String]) -> std::io::Result<(i32, String)> {
    let output = std::process::Command::new(program).args(arguments).output()?;
    let mut text = String::from_utf8_lossy(&output.stdout).into_owned();
    text.push_str(&String::from_utf8_lossy(&output.stderr));
    Ok((output.status.code().unwrap_or(-1), text))
}
