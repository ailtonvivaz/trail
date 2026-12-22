//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;

pub(crate) fn get_command_link() -> Tool {
    Tool {
        name: "get_command_link".into(),
        title: "Get command link".into(),
        description: "Where the terminal `trail` command link points (state absent, points_here, points_to_another_trail or not_trails; target, version, channel) and whether this process's PATH finds it, as trail cli status reports it. Change it with set_command_link; follow it with wait_for_state_change topic commandLink.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("Get command link"),
        output_schema: Some(schema::root_object(&[("channel", schema::enumeration(&values::<TrailInstallationChannel>())),("directoryOnPath", schema::boolean()),("firstOnPath", schema::string()),("location", schema::string()),("message", schema::string()),("pathHint", schema::string()),("state", schema::enumeration(&values::<TrailCommandLinkStatusState>())),("target", schema::string()),("targetExists", schema::boolean()),("targetVersion", schema::string())], &["state","directoryOnPath","channel"])),
        meta: None,
    }
}

pub(crate) fn set_command_link() -> Tool {
    Tool {
        name: "set_command_link".into(),
        title: "Set command link".into(),
        description: "Links this Trail as the terminal `trail` command (install; refuses a live link to another Trail), points it here over another Trail (replace) or removes the link when it points here or is broken (remove). Decides which Trail a terminal runs, so the user confirms first. Never edits shell profiles; a Homebrew install is refused. Read it with get_command_link.".into(),
        input_schema: schema::root_object(&[("operation", schema::described_enumeration("install, replace or remove.", &values::<TrailCommandLinkAction>()))], &["operation"]),
        annotations: support::mutating_annotations("Set command link", false, true),
        output_schema: Some(schema::root_object(&[("channel", schema::enumeration(&values::<TrailInstallationChannel>())),("directoryOnPath", schema::boolean()),("firstOnPath", schema::string()),("location", schema::string()),("message", schema::string()),("pathHint", schema::string()),("state", schema::enumeration(&values::<TrailCommandLinkStatusState>())),("target", schema::string()),("targetExists", schema::boolean()),("targetVersion", schema::string())], &["state","directoryOnPath","channel"])),
        meta: None,
    }
}
