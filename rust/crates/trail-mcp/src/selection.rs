//! Which tools a server publishes: the enabled toolsets plus explicit tool names.

use std::collections::HashSet;
use std::fmt;

use crate::toolsets::{self, Toolsets, TrailMcpSessionToolsets};
use crate::values::TrailToolset;

pub const DEFAULT_MAXIMUM_CONCURRENT_TOOL_CALLS: usize = 8;

/// `toolsets == None` and `includes_all == false` means "follow the saved toolsets of the daemon"
/// (read at startup and on every change). `--toolset` on the command line pins them for the session.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TrailMcpToolSelection {
    /// The toolsets this session is pinned to (always including `basic`); `None` follows the daemon.
    pub toolsets: Option<Toolsets>,
    /// Every tool of the catalog (`--toolset all`).
    pub includes_all: bool,
    pub tool_names: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrailMcpToolSelectionError {
    UnknownToolset(String),
    UnknownTool(String),
}

impl fmt::Display for TrailMcpToolSelectionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownToolset(toolset) => {
                write!(f, "Unknown Trail MCP toolset '{toolset}'. Available toolsets: {}, or all.", toolsets::ids())
            }
            Self::UnknownTool(tool) => write!(f, "Unknown Trail MCP tool '{tool}'."),
        }
    }
}

impl std::error::Error for TrailMcpToolSelectionError {}

impl TrailMcpToolSelection {
    pub fn new(toolsets: Option<Toolsets>, includes_all: bool, tool_names: Vec<String>) -> Self {
        let mut seen = HashSet::new();
        Self {
            toolsets: toolsets.map(|mut set| {
                set.insert(TrailToolset::Basic);
                set
            }),
            includes_all,
            tool_names: tool_names.into_iter().filter(|name| seen.insert(name.clone())).collect(),
        }
    }

    /// `all` selects every tool; other names are toolset ids. No names follow the daemon's toolsets.
    pub fn from_names(toolset_names: &[String], tool_names: Vec<String>) -> Result<Self, TrailMcpToolSelectionError> {
        let mut set = Toolsets::new();
        let mut includes_all = false;
        for name in toolset_names {
            if name == "all" {
                includes_all = true;
            } else if let Some(toolset) = TrailToolset::from_raw(name) {
                set.insert(toolset);
            } else {
                return Err(TrailMcpToolSelectionError::UnknownToolset(name.clone()));
            }
        }
        Ok(Self::new((!toolset_names.is_empty()).then_some(set), includes_all, tool_names))
    }

    /// Whether the command line fixed the toolsets, so the daemon's are not read.
    pub fn is_pinned(&self) -> bool {
        self.toolsets.is_some() || self.includes_all
    }

    /// The toolsets a pinned session starts with: every one for `all`, else the named ones; a
    /// session that follows the daemon starts with the default until the daemon answers.
    pub fn starting_toolsets(&self) -> Toolsets {
        if self.includes_all {
            TrailToolset::ALL.iter().copied().collect()
        } else {
            self.toolsets.clone().unwrap_or_else(toolsets::default_toolsets)
        }
    }

    pub fn starting_session(&self) -> TrailMcpSessionToolsets {
        TrailMcpSessionToolsets { enabled: self.starting_toolsets(), pinned: self.is_pinned() }
    }
}
