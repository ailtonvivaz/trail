//! Trail skills share their files across all surfaces: the MCP server lists them as resources,
//! `trail guide` prints one, and the skill installer writes them to disk, so what an agent reads
//! never depends on where it reads it.

use std::collections::{BTreeMap, HashSet};

use crate::catalog;
use crate::tool::Tool;
use crate::values::TrailToolset;

mod cli_commands;
pub mod installation;

pub use cli_commands::CLI_COMMANDS;

pub const NAME: &str = "trail";
pub const URI_PREFIX: &str = "skill://trail/";

/// `(package, path inside the package, text)`, sorted by package and path.
const SOURCES: &[(&str, &str, &str)] = include!(concat!(env!("OUT_DIR"), "/skill_sources.rs"));

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct File {
    /// Path inside the skill directory, such as `SKILL.md` or `references/recovery.md`.
    pub path: String,
    pub markdown: String,
    pub package: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Package {
    pub name: String,
    pub files: Vec<File>,
}

impl File {
    pub fn new(
        path: impl Into<String>,
        markdown: impl Into<String>,
        package: impl Into<String>,
    ) -> Self {
        Self {
            path: path.into(),
            markdown: markdown.into(),
            package: package.into(),
        }
    }

    pub fn topic(&self) -> Option<&str> {
        if self.path == "SKILL.md" {
            if self.package == NAME {
                None
            } else {
                self.package.strip_prefix("trail-")
            }
        } else {
            let name = self.path.strip_prefix("references/").unwrap_or(&self.path);
            Some(name.strip_suffix(".md").unwrap_or(name))
        }
    }

    pub fn uri(&self) -> String {
        match self.topic() {
            Some(topic) => format!("{URI_PREFIX}references/{topic}.md"),
            None => format!("{URI_PREFIX}SKILL.md"),
        }
    }

    /// A specialist is a topic under references/ in MCP and a standalone skill on disk. Accept the
    /// relative link a reader resolves from either entry point.
    pub fn matches(&self, requested: &str) -> bool {
        self.uri() == requested
            || (self.package != NAME
                && self.path != "SKILL.md"
                && requested == format!("{URI_PREFIX}references/{}", self.path))
    }

    /// The product guides declare a single-line description in their front matter.
    pub fn skill_description(&self) -> Option<&str> {
        if !self.markdown.starts_with("---\nname: ") {
            return None;
        }
        self.markdown
            .split('\n')
            .filter(|line| !line.is_empty())
            .nth(2)
            .and_then(|line| line.strip_prefix("description: "))
    }
}

/// The embedded guides, under the original topic names on the CLI and MCP while preserving the
/// package paths on disk.
pub fn guides() -> Vec<File> {
    SOURCES
        .iter()
        .map(|(package, path, markdown)| File::new(*path, *markdown, *package))
        .collect()
}

/// Topics a person or an agent can ask for by name, in reading order.
pub fn topics() -> Vec<String> {
    guides()
        .iter()
        .filter_map(|file| file.topic().map(str::to_owned))
        .chain(["commands".to_owned()])
        .collect()
}

/// All guides and the command map generated from this build.
pub fn files() -> Vec<File> {
    let mut files = guides();
    files.push(File::new(
        "references/commands.md",
        commands_reference(&catalog::current()),
        NAME,
    ));
    files
}

/// Look up an embedded entry without constructing the tool catalog.
pub fn markdown(topic: Option<&str>) -> Option<String> {
    if topic == Some("commands") {
        return Some(commands_reference(&catalog::current()));
    }
    guides()
        .into_iter()
        .find(|file| file.topic() == topic)
        .map(|file| file.markdown)
}

pub fn packages(files: &[File]) -> Vec<Package> {
    let mut grouped: BTreeMap<&str, Vec<File>> = BTreeMap::new();
    for file in files {
        grouped.entry(&file.package).or_default().push(file.clone());
    }
    grouped
        .into_iter()
        .map(|(name, files)| Package {
            name: name.to_owned(),
            files,
        })
        .collect()
}

/// The `trail` CLI command group that does what the MCP tool does.
pub fn cli_command(tool_name: &str) -> Option<&'static str> {
    CLI_COMMANDS
        .iter()
        .find(|(name, _)| *name == tool_name)
        .map(|(_, command)| *command)
}

/// Every tool of the catalog with whether it only reads and its CLI command, grouped by toolset:
/// built from the catalog, so it lists exactly what this Trail has. One line per tool.
pub fn commands_reference(definitions: &[Tool]) -> String {
    let mut lines = vec![
        "# Commands".to_owned(),
        String::new(),
        "MCP tools and related `trail` commands by toolset. Check the operation before acting. Ask before erasing data or changing device state. Use `confirm: true` or `--confirm` only for an approved effect that requires confirmation.".to_owned(),
        "MCP lists enabled toolsets. Check `list_toolsets` and ask before using `set_toolsets`. CLI commands are independent of MCP selection.".to_owned(),
    ];
    let mut listed: HashSet<&str> = HashSet::new();
    for toolset in TrailToolset::ALL {
        let names = toolset.tool_names();
        let tools: Vec<&Tool> = definitions
            .iter()
            .filter(|tool| names.contains(&tool.name.as_str()))
            .collect();
        if tools.is_empty() {
            continue;
        }
        lines.extend([
            String::new(),
            format!("## {}", toolset.as_str()),
            String::new(),
        ]);
        lines.extend(tools.iter().map(|tool| line(tool)));
        listed.extend(tools.iter().map(|tool| tool.name.as_str()));
    }
    let other: Vec<&Tool> = definitions
        .iter()
        .filter(|tool| !listed.contains(tool.name.as_str()))
        .collect();
    if !other.is_empty() {
        lines.extend([String::new(), "## other".to_owned(), String::new()]);
        lines.extend(other.iter().map(|tool| line(tool)));
    }
    lines.join("\n") + "\n"
}

/// Tools that only do what cannot be undone start with one of these verbs.
const IRREVERSIBLE_PREFIXES: [&str; 3] = ["erase_", "delete_", "forget_"];

fn line(tool: &Tool) -> String {
    let kind = if tool.annotations.read_only_hint {
        "read"
    } else if IRREVERSIBLE_PREFIXES
        .iter()
        .any(|prefix| tool.name.starts_with(prefix))
    {
        "erases"
    } else {
        "changes"
    };
    let cli = cli_command(&tool.name).map_or_else(String::new, |command| format!(" → `{command}`"));
    format!("- `{}` ({kind}){cli}", tool.name)
}
