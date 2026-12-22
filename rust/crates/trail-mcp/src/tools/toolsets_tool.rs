//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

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
