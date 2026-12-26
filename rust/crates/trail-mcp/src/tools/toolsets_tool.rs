//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::publication::SessionPublication;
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
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Mcp, "toolsets");

pub(crate) fn list_toolsets() -> Tool {
    Tool {
        name: "list_toolsets".into(),
        title: "List Toolsets".into(),
        description: "Lists the Trail toolsets (groups of tools) with whether each is on in this session (enabled) and in the setting sessions start with (saved), what it adds and how many tools it has. Tools of a toolset that is off are not listed; set_toolsets turns one on.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("List Toolsets"),
        output_schema: Some(schema::root_object(&[("howToEnable", schema::string()),("pinned", schema::boolean()),("toolsets", schema::array(schema::object(&[("enabled", schema::boolean()),("id", schema::enumeration(&values::<TrailToolset>())),("saved", schema::boolean()),("summary", schema::string()),("tools", schema::integer_range(Some(0), None))], &["id","enabled","summary","tools"])))], &["toolsets","pinned","howToEnable"])),
        meta: None,
    }
}

pub(crate) fn set_toolsets() -> Tool {
    Tool {
        name: "set_toolsets".into(),
        title: "Set Toolsets".into(),
        description: format!(
            "Turns Trail toolsets on or off in this session. Turn on what the task needs, without asking. Pass `enable` and/or `disable` (toolset ids), or `only` for the exact set. `basic` cannot be turned off. `save: true` also changes what every agent of this installation starts with: only when the user asks for it. {}",
            toolsets::RELOAD_NOTE
        ),
        input_schema: schema::root_object(
            &[
                (
                    "disable",
                    json!({"description": "Toolsets to turn off (not basic).","items": schema::enumeration(&values::<TrailToolset>()),"maxItems": 9,"type": "array"}),
                ),
                (
                    "enable",
                    json!({"description": "Toolsets to turn on.","items": schema::enumeration(&values::<TrailToolset>()),"maxItems": 9,"type": "array"}),
                ),
                (
                    "only",
                    json!({"description": "Exactly these toolsets, plus basic; excludes enable and disable.","items": schema::enumeration(&values::<TrailToolset>()),"maxItems": 9,"type": "array"}),
                ),
                (
                    "save",
                    schema::described_boolean(
                        "Also change the setting every session starts with; without it only this session changes.",
                    ),
                ),
            ],
            &[],
        ),
        annotations: support::mutating_annotations("Set Toolsets", false, true),
        output_schema: Some(schema::root_object(
            &[
                ("changed", schema::boolean()),
                ("disabled", disabled_schema()),
                ("enabled", disabled_schema()),
                ("note", schema::string()),
                ("saved", disabled_schema()),
            ],
            &["enabled", "disabled", "changed", "note"],
        )),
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
    if let Some(publication) = SessionPublication::current() {
        return Ok(publication.session());
    }
    Ok(TrailMcpSessionToolsets { enabled: enabled_toolsets(&context.client.toolsets().await?), pinned: false })
}

/// The setting sessions start with; `None` when the daemon cannot say, which hides nothing of the
/// session.
async fn saved_toolsets(context: &ToolContext) -> Option<Toolsets> {
    match context.client.toolsets().await {
        Ok(settings) => Some(enabled_toolsets(&settings)),
        Err(error) => {
            LOG.debug("list_toolsets could not read the saved toolsets", &[("error", LogValue::error(&error))]);
            None
        }
    }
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
    let saved = saved_toolsets(&context).await;
    let entries: Vec<_> = TrailToolset::ALL
        .iter()
        .map(|toolset| {
            let mut entry = json!({
                "id": toolset.as_str(),
                "enabled": session.enabled.contains(toolset),
                "summary": toolset.summary(),
                "tools": toolset.tool_names().len(),
            });
            if let Some(saved) = &saved {
                entry["saved"] = saved.contains(toolset).into();
            }
            entry
        })
        .collect();
    let (on, off) = on_and_off(&session.enabled);
    let off = if off.is_empty() { "none".to_owned() } else { off.join(", ") };
    answer(
        &format!("Toolsets on: {}. Off: {off}.", on.join(", ")),
        &json!({
            "toolsets": entries,
            "pinned": session.pinned,
            "howToEnable": toolsets::guidance(session.pinned),
        }),
    )
}

#[derive(Deserialize)]
struct Arguments {
    enable: Option<Vec<String>>,
    disable: Option<Vec<String>>,
    only: Option<Vec<String>>,
    #[serde(default)]
    save: Option<bool>,
}

async fn set(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["enable", "disable", "only", "save"])?;
    let save = arguments.save == Some(true);
    // Only the saved setting can change when the session is pinned, or when there is none (outside a
    // server).
    let session = SessionPublication::current().filter(|publication| !publication.session().pinned);
    if session.is_none() && !save {
        return refuse(toolsets::PINNED_NOTE);
    }
    let mut changed = false;
    let mut saved = None;
    // The daemon's part comes first: when it fails, nothing has changed yet.
    if save {
        let before = enabled_toolsets(&context.client.toolsets().await?);
        let asked = requested(&arguments, &before)?
            .iter()
            .filter_map(|toolset| trail_client_models::TrailToolset::from_raw(toolset.as_str()))
            .collect();
        let after = enabled_toolsets(&context.client.set_toolsets(asked).await?);
        changed = after != before;
        saved = Some(after);
    }
    if let Some(publication) = &session {
        // Known here, the setting does not come back a moment later, through the topic, over what the
        // session asks for next.
        if let Some(saved) = &saved {
            publication.follow(saved.clone());
        }
        changed |= publication.apply(|current| requested(&arguments, current))?;
    }
    let (on, off) = on_and_off(&session_toolsets(&context).await?.enabled);
    let saved = saved.map(|saved| on_and_off(&saved).0);
    let mut text = format!("Toolsets on in this session: {}.", on.join(", "));
    if let Some(saved) = &saved {
        text += &format!(" Every session starts with: {}.", saved.join(", "));
    }
    if !changed {
        text += " Nothing changed.";
    }
    let note = if session.is_some() { toolsets::RELOAD_NOTE } else { toolsets::PINNED_NOTE };
    let mut output = json!({ "enabled": on, "disabled": off, "changed": changed, "note": note });
    if let Some(saved) = saved {
        output["saved"] = json!(saved);
    }
    answer(&text, &output)
}

fn requested(arguments: &Arguments, current: &Toolsets) -> Result<Toolsets, ToolFailure> {
    let Arguments { enable, disable, only, .. } = arguments;
    if enable.is_none() && disable.is_none() && only.is_none() {
        return refuse(format!("Pass enable, disable, or only (toolset ids: {}).", toolsets::ids()));
    }
    if let Some(only) = only {
        if enable.is_some() || disable.is_some() {
            return refuse("only cannot be combined with enable or disable.");
        }
        let mut requested = parse(only)?;
        requested.insert(TrailToolset::Basic);
        return Ok(requested);
    }
    let disable = parse(disable.as_deref().unwrap_or_default())?;
    if disable.contains(&TrailToolset::Basic) {
        return refuse("basic cannot be turned off: it holds the loop and set_toolsets itself.");
    }
    let mut requested = current.clone();
    requested.extend(parse(enable.as_deref().unwrap_or_default())?);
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
