//! The published catalog: every tool definition, decorated the same way whoever reads it.

use std::collections::HashSet;
use std::sync::LazyLock;

use serde_json::Value;

use crate::confirmation;
use crate::publication::ToolDefinition;
use crate::selection::{TrailMcpToolSelection, TrailMcpToolSelectionError};
use crate::tool::Tool;
use crate::tool_context::ToolContext;
use crate::tools;
use crate::toolsets::Toolsets;
use crate::values::TrailToolset;

/// Claude Code defers MCP tools behind tool search and shows only their names; the drive loop is
/// what every session calls first, so it asks to be loaded upfront.
pub const ALWAYS_LOAD_METADATA_KEY: &str = "anthropic/alwaysLoad";

/// The six tools Claude Code loads upfront.
pub const ALWAYS_LOAD_TOOL_NAMES: [&str; 6] = ["snapshot", "tap", "type_text", "swipe", "scroll", "list_devices"];

/// Every tool with its body, in the order of [`current`].
pub fn definitions(context: ToolContext) -> Vec<ToolDefinition> {
    let mut handlers = tools::handlers(context);
    let definitions = current()
        .into_iter()
        .map(|tool| {
            let handler = handlers.take(&tool);
            ToolDefinition { tool, handler }
        })
        .collect();
    assert!(handlers.is_empty(), "A tool body has no tool in the catalog.");
    definitions
}

/// Every tool, as published when every toolset is on.
pub fn current() -> Vec<Tool> {
    // Writing every schema costs far more than copying them, and one server start asks more than once.
    static PUBLISHED: LazyLock<Vec<Tool>> = LazyLock::new(|| {
        tools::definitions()
            .into_iter()
            .map(loading_drive_tools_upfront)
            .map(accepting_confirmation)
            .map(reporting_user_decision)
            .collect()
    });
    PUBLISHED.clone()
}

fn loading_drive_tools_upfront(mut tool: Tool) -> Tool {
    if ALWAYS_LOAD_TOOL_NAMES.contains(&tool.name.as_str()) {
        tool.meta.get_or_insert_default().insert(ALWAYS_LOAD_METADATA_KEY.into(), Value::Bool(true));
    }
    tool
}

/// An irreversible tool takes `confirm: true` from an agent whose client cannot ask the user.
fn accepting_confirmation(mut tool: Tool) -> Tool {
    let name = tool.name.as_str();
    if !confirmation::takes_confirm_argument(name) || confirmation::SELF_CONFIRMED_TOOLS.contains(&name) {
        return tool;
    }
    if name != "run_scenario" && confirmation::DAEMON_CONFIRMED_TOOLS.contains(&name) {
        tool.description.push_str(confirmation::DAEMON_CONFIRMATION_GUIDANCE);
    }
    tool.input_schema = confirmation::adding_confirm(tool.input_schema);
    tool
}

fn reporting_user_decision(mut tool: Tool) -> Tool {
    tool.output_schema = tool.output_schema.map(confirmation::adding_user_decision);
    tool
}

/// Fails for an explicit tool name the catalog does not have.
pub fn validate(selection: &TrailMcpToolSelection, definitions: &[Tool]) -> Result<(), TrailMcpToolSelectionError> {
    let known: HashSet<&str> = definitions.iter().map(|tool| tool.name.as_str()).collect();
    match selection.tool_names.iter().find(|name| !known.contains(name.as_str())) {
        Some(name) => Err(TrailMcpToolSelectionError::UnknownTool(name.clone())),
        None => Ok(()),
    }
}

/// The names published for `enabled` toolsets (`basic` always) plus the selection's explicit tools;
/// `None` for every tool.
pub fn published_names(selection: &TrailMcpToolSelection, enabled: &Toolsets) -> Option<HashSet<String>> {
    if selection.includes_all {
        return None;
    }
    let mut names: HashSet<String> = selection.tool_names.iter().cloned().collect();
    for toolset in enabled.iter().copied().chain([TrailToolset::Basic]) {
        names.extend(toolset.tool_names().into_iter().map(String::from));
    }
    Some(names)
}

/// The catalog filtered by the selection, in catalog order. A selection that follows the daemon is
/// read here as `basic` only: the server reads the daemon at startup.
pub fn selected(selection: &TrailMcpToolSelection) -> Result<Vec<Tool>, TrailMcpToolSelectionError> {
    let definitions = current();
    validate(selection, &definitions)?;
    let names = published_names(selection, &selection.starting_toolsets());
    Ok(match names {
        None => definitions,
        Some(names) => definitions.into_iter().filter(|tool| names.contains(&tool.name)).collect(),
    })
}
