//! What the server publishes in `tools/list` for one selection, measured in bytes: the yardstick for
//! the catalog's budget, built without a daemon.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::catalog;
use crate::instructions;
use crate::selection::{TrailMcpToolSelection, TrailMcpToolSelectionError};
use crate::tool::Tool;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub name: String,
    /// UTF-8 bytes of the description string.
    pub description_bytes: usize,
    /// Bytes of the encoded input schema.
    pub input_schema_bytes: usize,
    /// Bytes of the encoded output schema (0 when the tool has none).
    pub output_schema_bytes: usize,
    /// Bytes of `{name, description, inputSchema}`: the part every client puts in the model's context.
    pub visible_bytes: usize,
    /// Bytes of the whole encoded tool, as sent in `tools/list`.
    pub wire_bytes: usize,
    /// Whether the tool asks Claude Code to load it upfront.
    pub always_load: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LargestTool {
    pub name: String,
    pub visible_bytes: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailMcpCatalogReport {
    pub tools: Vec<Entry>,
    pub tool_count: usize,
    pub visible_bytes: usize,
    pub output_schema_bytes: usize,
    pub wire_bytes: usize,
    pub always_load_count: usize,
    /// Bytes of `{name, description, inputSchema}` of the always-load tools.
    pub always_load_visible_bytes: usize,
    /// UTF-8 bytes of the names of the other tools.
    pub deferred_name_bytes: usize,
    /// UTF-8 bytes of the server's `instructions` for this selection.
    pub instructions_bytes: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub largest_visible_tool: Option<LargestTool>,
}

impl TrailMcpCatalogReport {
    pub fn make(selection: &TrailMcpToolSelection) -> Result<Self, TrailMcpToolSelectionError> {
        let entries: Vec<Entry> = catalog::selected(selection)?.iter().map(entry).collect();
        let sum = |value: fn(&Entry) -> usize| entries.iter().map(value).sum::<usize>();
        // The first of the largest, as the listing order decides.
        let mut largest: Option<&Entry> = None;
        for candidate in &entries {
            if largest.is_none_or(|current| current.visible_bytes < candidate.visible_bytes) {
                largest = Some(candidate);
            }
        }
        Ok(Self {
            tool_count: entries.len(),
            visible_bytes: sum(|entry| entry.visible_bytes),
            output_schema_bytes: sum(|entry| entry.output_schema_bytes),
            wire_bytes: sum(|entry| entry.wire_bytes),
            always_load_count: entries.iter().filter(|entry| entry.always_load).count(),
            always_load_visible_bytes: entries
                .iter()
                .filter(|entry| entry.always_load)
                .map(|entry| entry.visible_bytes)
                .sum(),
            deferred_name_bytes: entries
                .iter()
                .filter(|entry| !entry.always_load)
                .map(|entry| entry.name.len())
                .sum(),
            instructions_bytes: instructions::instructions(&selection.starting_toolsets(), true)
                .len(),
            largest_visible_tool: largest.map(|entry| LargestTool {
                name: entry.name.clone(),
                visible_bytes: entry.visible_bytes,
            }),
            tools: entries,
        })
    }
}

fn encoded_length<T: Serialize>(value: &T) -> usize {
    serde_json::to_vec(value)
        .expect("tool definitions hold only JSON values with string keys")
        .len()
}

fn entry(tool: &Tool) -> Entry {
    let visible = json!({
        "name": tool.name,
        "description": tool.description,
        "inputSchema": tool.input_schema,
    });
    Entry {
        name: tool.name.clone(),
        description_bytes: tool.description.len(),
        input_schema_bytes: encoded_length(&tool.input_schema),
        output_schema_bytes: tool.output_schema.as_ref().map_or(0, encoded_length),
        visible_bytes: encoded_length(&visible),
        wire_bytes: encoded_length(tool),
        always_load: tool
            .meta
            .as_ref()
            .and_then(|meta| meta.get(catalog::ALWAYS_LOAD_METADATA_KEY))
            == Some(&Value::Bool(true)),
    }
}
