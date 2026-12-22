//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments, refuse};
use crate::toolsets::{self, Toolsets, TrailMcpSessionToolsets, enabled_toolsets};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeSet;

pub(crate) fn list_toolsets() -> Tool {
    Tool {
        name: "list_toolsets".into(),
        title: "List Toolsets".into(),
        description: "Lists the Trail toolsets (groups of tools) with whether each is on in this session, what it adds and how many tools it has. Tools of a toolset that is off are not listed; set_toolsets turns one on.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("List Toolsets"),
        output_schema: Some(schema::root_object(&[("howToEnable", schema::string()),("pinned", schema::boolean()),("toolsets", schema::array(schema::object(&[("enabled", schema::boolean()),("id", schema::enumeration(&values::<TrailToolset>())),("summary", schema::string()),("tools", schema::integer_range(Some(0), None))], &["id","enabled","summary","tools"])))], &["toolsets","pinned","howToEnable"])),
        meta: None,
    }
}

pub(crate) fn set_toolsets() -> Tool {
    Tool {
        name: "set_toolsets".into(),
        title: "Set Toolsets".into(),
        description: "Turns Trail toolsets on or off for every agent of this installation. Ask the user before changing: pass `enable` and/or `disable` (toolset ids), or `only` for the exact set. `basic` cannot be turned off. The tool list reloads in clients that support list_changed (Claude Code); otherwise the change applies in the next session.".into(),
        input_schema: schema::root_object(&[("disable", json!({"description": "Toolsets to turn off (not basic).","items": schema::enumeration(&values::<TrailToolset>()),"maxItems": 9,"type": "array"})),("enable", json!({"description": "Toolsets to turn on.","items": schema::enumeration(&values::<TrailToolset>()),"maxItems": 9,"type": "array"})),("only", json!({"description": "Exactly these toolsets, plus basic; excludes enable and disable.","items": schema::enumeration(&values::<TrailToolset>()),"maxItems": 9,"type": "array"}))], &[]),
        annotations: support::mutating_annotations("Set Toolsets", false, true),
        output_schema: Some(schema::root_object(&[("changed", schema::boolean()),("disabled", disabled_schema()),("enabled", disabled_schema()),("note", schema::string())], &["enabled","disabled","changed","note"])),
        meta: None,
    }
}

fn disabled_schema() -> Value {
    schema::array(schema::enumeration(&values::<TrailToolset>()))
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("list_toolsets", list);
    handlers.tool("set_toolsets", set);
}

/// The toolsets of this session: what it publishes, else the saved setting.
pub(super) async fn session_toolsets(
    context: &ToolContext,
) -> Result<TrailMcpSessionToolsets, trail_client::TrailClientError> {
    if let Some(session) = TrailMcpSessionToolsets::current() {
        return Ok(session);
    }
    Ok(TrailMcpSessionToolsets { enabled: enabled_toolsets(&context.client.toolsets().await?), pinned: false })
}

/// The ids of the toolsets that are on, and of those that are off, in the catalog's order.
fn on_and_off(enabled: &Toolsets) -> (Vec<&'static str>, Vec<&'static str>) {
    let (on, off): (Vec<TrailToolset>, Vec<TrailToolset>) =
        TrailToolset::ALL.iter().partition(|toolset| enabled.contains(toolset));
    let ids = |toolsets: Vec<TrailToolset>| toolsets.into_iter().map(TrailToolset::as_str).collect();
    (ids(on), ids(off))
}

async fn list(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    let session = session_toolsets(&context).await?;
    let entries: Vec<_> = TrailToolset::ALL
        .iter()
        .map(|toolset| {
            json!({
                "id": toolset.as_str(),
                "enabled": session.enabled.contains(toolset),
                "summary": toolset.summary(),
                "tools": toolset.tool_names().len(),
            })
        })
        .collect();
    let (on, off) = on_and_off(&session.enabled);
    let off = if off.is_empty() { "none".to_owned() } else { off.join(", ") };
    answer(
        &format!("Toolsets on: {}. Off: {off}.", on.join(", ")),
        &json!({
            "toolsets": entries,
            "pinned": session.pinned,
            "howToEnable": if session.pinned { toolsets::PINNED_NOTE } else { toolsets::HOW_TO_ENABLE },
        }),
    )
}

#[derive(Deserialize)]
struct Arguments {
    enable: Option<Vec<String>>,
    disable: Option<Vec<String>>,
    only: Option<Vec<String>>,
}

async fn set(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["enable", "disable", "only"])?;
    let current = enabled_toolsets(&context.client.toolsets().await?);
    let requested: BTreeSet<_> = requested(arguments, &current)?
        .iter()
        .filter_map(|toolset| trail_client_models::TrailToolset::from_raw(toolset.as_str()))
        .collect();
    let saved = enabled_toolsets(&context.client.set_toolsets(requested).await?);
    let changed = saved != current;
    let pinned = TrailMcpSessionToolsets::current().is_some_and(|session| session.pinned);
    let (on, off) = on_and_off(&saved);
    let state = if changed { "Toolsets now on" } else { "Toolsets unchanged, on" };
    answer(
        &format!("{state}: {}.", on.join(", ")),
        &json!({
            "enabled": on,
            "disabled": off,
            "changed": changed,
            "note": if pinned { toolsets::PINNED_NOTE } else { toolsets::RELOAD_NOTE },
        }),
    )
}

fn requested(arguments: Arguments, current: &Toolsets) -> Result<Toolsets, ToolFailure> {
    let Arguments { enable, disable, only } = arguments;
    if enable.is_none() && disable.is_none() && only.is_none() {
        return refuse(format!("Pass enable, disable, or only (toolset ids: {}).", toolsets::ids()));
    }
    if let Some(only) = only {
        if enable.is_some() || disable.is_some() {
            return refuse("only cannot be combined with enable or disable.");
        }
        let mut requested = parse(&only)?;
        requested.insert(TrailToolset::Basic);
        return Ok(requested);
    }
    let disable = parse(&disable.unwrap_or_default())?;
    if disable.contains(&TrailToolset::Basic) {
        return refuse("basic cannot be turned off: it holds the loop and set_toolsets itself.");
    }
    let mut requested = current.clone();
    requested.extend(parse(&enable.unwrap_or_default())?);
    requested.retain(|toolset| !disable.contains(toolset));
    Ok(requested)
}

fn parse(ids: &[String]) -> Result<Toolsets, ToolFailure> {
    ids.iter()
        .map(|id| match TrailToolset::from_raw(id) {
            Some(toolset) => Ok(toolset),
            None => refuse(format!("Unknown toolset '{id}'. Toolsets: {}.", toolsets::ids())),
        })
        .collect()
}
