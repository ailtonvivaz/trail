//! Who a client is, as the mirror shows it to the person: the kind of client, an instance id that
//! stays the same for the whole session of whoever drives the device, and a display name.
//!
//! Identity is the session, not the tool: two Claude Code sessions are two clients. An agent that
//! calls the CLI once per command is one client for its whole session, because its instance id comes
//! from the agent's session id, not from the CLI process.

use std::path::Path;

use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
use trail_api::ClientKind;
use unicode_segmentation::UnicodeSegmentation as _;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailClientIdentity {
    pub kind: ClientKind,
    pub instance_id: String,
    /// Data, never localized copy ("Claude Code", "Ghostty"); `None` when nothing names the client.
    pub name: Option<String>,
}

impl TrailClientIdentity {
    /// At most this many UTF-8 bytes of name travel (`X-Trail-Client-Name`).
    pub const MAXIMUM_NAME_BYTES: usize = 64;

    pub fn new(kind: ClientKind, instance_id: impl Into<String>, name: Option<&str>) -> Self {
        Self { kind, instance_id: instance_id.into(), name: name.and_then(Self::sanitized_name) }
    }

    /// Trims, drops control characters and cuts to the maximum on a character boundary; `None` when
    /// nothing is left.
    pub fn sanitized_name(raw: &str) -> Option<String> {
        let filtered: String = raw.chars().filter(|c| !is_control_or_format(*c)).collect();
        let cleaned = filtered.trim();
        let mut result = String::new();
        for character in cleaned.graphemes(true) {
            if result.len() + character.len() > Self::MAXIMUM_NAME_BYTES {
                break;
            }
            result.push_str(character);
        }
        (!result.is_empty()).then_some(result)
    }
}

/// Unicode general categories Cc and Cf.
fn is_control_or_format(c: char) -> bool {
    c.is_control()
        || matches!(u32::from(c),
            0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F | 0x890..=0x891 | 0x8E2 | 0x180E | 0x200B..=0x200F
            | 0x202A..=0x202E | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD
            | 0x13430..=0x1343F | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0001 | 0xE0020..=0xE007F)
}

/// An agent Trail recognizes when it drives the CLI or connects over MCP.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct KnownAgent {
    /// Short, stable id used in instance ids ("claude", "codex").
    pub id: &'static str,
    /// What the mirror shows ("Claude Code").
    pub name: &'static str,
    /// Executable names this agent runs as (parent process chain of the CLI).
    executables: &'static [&'static str],
    /// `clientInfo.name` values its MCP client sends in `initialize`.
    mcp_client_names: &'static [&'static str],
}

const CLAUDE: KnownAgent = KnownAgent {
    id: "claude",
    name: "Claude Code",
    executables: &["claude"],
    mcp_client_names: &["claude-code", "claude code", "claude"],
};

impl KnownAgent {
    pub const ALL: [Self; 5] = [
        CLAUDE,
        Self {
            id: "codex",
            name: "Codex",
            executables: &["codex"],
            mcp_client_names: &["codex", "codex-mcp-client", "codex_mcp_client"],
        },
        Self {
            id: "cursor",
            name: "Cursor",
            executables: &["cursor-agent"],
            mcp_client_names: &["cursor", "cursor-vscode"],
        },
        Self {
            id: "gemini",
            name: "Gemini CLI",
            executables: &["gemini"],
            mcp_client_names: &["gemini-cli", "gemini"],
        },
        Self { id: "opencode", name: "OpenCode", executables: &["opencode"], mcp_client_names: &["opencode"] },
    ];

    /// The agent an MCP `clientInfo.name` stands for, if Trail knows it.
    pub fn for_mcp_client_name(name: &str) -> Option<Self> {
        let key = name.to_lowercase();
        let key = key.trim();
        Self::ALL.into_iter().find(|agent| agent.mcp_client_names.contains(&key))
    }

    /// The agent a process is, by its executable or, for an agent run by an interpreter (`node`
    /// running Gemini CLI) or through a launcher, by its first arguments.
    pub fn for_process(process: &ClientParentProcess) -> Option<Self> {
        std::iter::once(&process.executable_path)
            .chain(process.arguments.iter().take(2))
            .find_map(|candidate| Self::for_executable(candidate))
    }

    pub fn for_executable(path: &str) -> Option<Self> {
        let mut name = Path::new(path).file_name()?.to_string_lossy().to_lowercase();
        // Windows names executables `claude.exe`.
        if let Some(stripped) = name.strip_suffix(".exe") {
            name = stripped.to_owned();
        }
        for suffix in [".js", ".mjs", ".cjs"] {
            if let Some(stripped) = name.strip_suffix(suffix) {
                name = stripped.to_owned();
            }
        }
        Self::ALL.into_iter().find(|agent| {
            agent.executables.contains(&name.as_str())
                // npm's Codex runs a vendor binary named for its platform triple.
                || agent.executables.iter().any(|executable| {
                    name.strip_prefix(executable).is_some_and(|rest| rest.starts_with('-'))
                        && name.ends_with("-apple-darwin")
                })
        })
    }
}

/// One process above the CLI: its pid, executable path and first arguments (argv[0...]).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ClientParentProcess {
    pub pid: i32,
    pub executable_path: String,
    pub arguments: Vec<String>,
}

impl ClientParentProcess {
    pub fn new(pid: i32, executable_path: impl Into<String>, arguments: &[&str]) -> Self {
        Self {
            pid,
            executable_path: executable_path.into(),
            arguments: arguments.iter().map(|argument| (*argument).to_owned()).collect(),
        }
    }
}

/// Works out who runs the CLI, in order: an agent that says so in the environment (with its session
/// id), an agent among the parent processes (by executable or arguments), the terminal
/// (`TERM_PROGRAM`, one client per terminal session), or nothing but the CLI itself.
pub struct ClientIdentityDetector;

type Environment<'a> = &'a dyn Fn(&str) -> Option<String>;

impl ClientIdentityDetector {
    pub fn cli(
        environment: Environment<'_>,
        parent_processes: &[ClientParentProcess],
        fallback_instance_id: &str,
    ) -> TrailClientIdentity {
        let terminal = environment("TERM_PROGRAM").and_then(|program| Self::terminal_name(&program));
        let identity =
            |instance_id: String, name: Option<&str>| TrailClientIdentity::new(ClientKind::Cli, instance_id, name);
        if let Some(session) = Self::identity_token(environment("TRAIL_SESSION_ID")) {
            return identity(format!("cli-task-{session}"), terminal.as_deref());
        }
        if let Some(thread) = Self::identity_token(environment("CODEX_THREAD_ID")) {
            return identity(format!("cli-codex-{thread}"), Some("Codex"));
        }
        // Claude Code exports these to every command its tools run.
        if environment("CLAUDECODE").as_deref() == Some("1") {
            if let Some(session) = Self::identity_token(environment("CLAUDE_CODE_SESSION_ID")) {
                return identity(format!("cli-{}-{session}", CLAUDE.id), Some(CLAUDE.name));
            }
            if let Some(pid) = Self::identity_token(environment("CLAUDE_PID")) {
                return identity(format!("cli-{}-pid-{pid}", CLAUDE.id), Some(CLAUDE.name));
            }
        }
        for process in parent_processes {
            if let Some(agent) = KnownAgent::for_process(process) {
                return identity(format!("cli-{}-pid-{}", agent.id, process.pid), Some(agent.name));
            }
        }
        let instance_id = Self::terminal_session_instance_id(environment, parent_processes)
            .unwrap_or_else(|| fallback_instance_id.to_owned());
        identity(instance_id, terminal.as_deref())
    }

    /// One id for every command typed in the same terminal session, so a person running the CLI by
    /// hand is one client: the terminal's own session id, else the shell that runs the CLI.
    fn terminal_session_instance_id(
        environment: Environment<'_>,
        parent_processes: &[ClientParentProcess],
    ) -> Option<String> {
        // Ids unique on the computer (they carry a UUID); a pane or window number is only unique
        // inside one terminal process, so those terminals fall back to the shell.
        for key in ["TERM_SESSION_ID", "ITERM_SESSION_ID"] {
            if let Some(token) = Self::identity_token(environment(key).map(|raw| Self::sanitized_token(&raw))) {
                return Some(format!("cli-term-{token}"));
            }
        }
        parent_processes.first().map(|process| format!("cli-term-pid-{}", process.pid))
    }

    /// A raw session id with every character an instance id does not take turned into `-`.
    fn sanitized_token(raw: &str) -> String {
        raw.chars().map(|c| if is_token_character(c) { c } else { '-' }).collect()
    }

    /// The name a terminal's `TERM_PROGRAM` stands for.
    fn terminal_name(program: &str) -> Option<String> {
        let name = match program.to_lowercase().as_str() {
            "" => return None,
            "apple_terminal" => "Terminal",
            "iterm.app" => "iTerm2",
            "vscode" => "VS Code",
            "ghostty" => "Ghostty",
            "wezterm" => "WezTerm",
            "warpterminal" => "Warp",
            _ => program,
        };
        Some(name.to_owned())
    }

    pub fn is_valid_session_id(value: &str) -> bool {
        Self::identity_token(Some(value.to_owned())).is_some()
    }

    /// A value safe inside an instance id: letters, digits, `-`, `_`, `.`, at most 64 bytes.
    fn identity_token(raw: Option<String>) -> Option<String> {
        raw.filter(|raw| !raw.is_empty() && raw.len() <= 64 && raw.chars().all(is_token_character))
    }

    /// The CLI's parent processes, nearest first, up to `limit` (the first process ends the chain).
    pub fn live_parent_processes(limit: usize) -> Vec<ClientParentProcess> {
        let refresh = ProcessRefreshKind::nothing().with_exe(UpdateKind::Always).with_cmd(UpdateKind::Always);
        let mut system = System::new();
        let mut load = |pid: Pid| {
            system.refresh_processes_specifics(ProcessesToUpdate::Some(&[pid]), false, refresh);
            system.process(pid).map(|process| {
                let executable = process.exe().map(|path| path.to_string_lossy().into_owned());
                let arguments: Vec<String> =
                    process.cmd().iter().take(3).map(|a| a.to_string_lossy().into_owned()).collect();
                (process.parent(), executable, arguments)
            })
        };
        let mut chain = Vec::new();
        let mut next = load(Pid::from_u32(std::process::id())).and_then(|(parent, ..)| parent);
        while let Some(pid) = next {
            if pid.as_u32() <= 1 || chain.len() >= limit {
                break;
            }
            let Some((parent, Some(executable_path), arguments)) = load(pid) else { break };
            let Ok(number) = i32::try_from(pid.as_u32()) else { break };
            chain.push(ClientParentProcess { pid: number, executable_path, arguments });
            next = parent.filter(|parent| *parent != pid);
        }
        chain
    }

    /// The identity of this CLI process: who runs it (agent session, parent agent, terminal), with a
    /// fresh `cli-<uuid>` when nothing longer-lived names it.
    pub fn current_cli(environment: Environment<'_>) -> TrailClientIdentity {
        Self::cli(environment, &Self::live_parent_processes(8), &format!("cli-{}", uuid::Uuid::new_v4()))
    }

    /// The identity of an MCP server process before `initialize`: no name yet.
    pub fn mcp() -> TrailClientIdentity {
        TrailClientIdentity::new(ClientKind::Mcp, format!("mcp-{}", uuid::Uuid::new_v4()), None)
    }

    /// The name an MCP client's `clientInfo.name` shows as: the agent Trail knows, else the value as
    /// sent (data, never localized).
    pub fn mcp_display_name(client_info_name: &str) -> Option<String> {
        match KnownAgent::for_mcp_client_name(client_info_name) {
            Some(agent) => Some(agent.name.to_owned()),
            None => TrailClientIdentity::sanitized_name(client_info_name),
        }
    }
}

fn is_token_character(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.')
}
