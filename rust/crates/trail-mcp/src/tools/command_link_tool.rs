//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments, refuse};
use crate::values::*;
use serde::Deserialize;
use trail_client::installation::{TrailCommandLinkAction, TrailCommandLinkReport};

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

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_command_link", read);
    handlers.tool("set_command_link", change);
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    told(&context.client.command_link_report()?)
}

#[derive(Deserialize)]
struct Arguments {
    operation: String,
}

async fn change(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["operation"])?;
    let Some(action) = TrailCommandLinkAction::from_raw(&arguments.operation) else {
        return refuse("operation must be install, replace or remove.");
    };
    told(&context.client.change_command_link(action)?)
}

fn told(report: &TrailCommandLinkReport) -> ToolAnswer {
    let target = report.target.as_ref().map(|target| format!(" -> {target}")).unwrap_or_default();
    answer(&format!("Command link {}{target}.", report.state.as_str()), report)
}
