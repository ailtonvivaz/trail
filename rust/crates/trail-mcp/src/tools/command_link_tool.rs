//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use trail_client::installation::{TrailCommandLinkAction, TrailCommandLinkReport};

fn command_link_schema() -> Value {
    let mut sources = values::<TrailInstallationChannel>();
    sources.push("native");
    let installation = schema::object(
        &[
            ("command", schema::string()),
            ("launcher", schema::string()),
            ("source", schema::enumeration(&sources)),
            ("version", schema::string()),
            ("current", schema::boolean()),
            ("firstOnPath", schema::boolean()),
            ("pathCommands", schema::array(schema::string())),
            ("cliRequested", schema::boolean()),
            ("desktopRequested", schema::boolean()),
            ("pathAdded", schema::boolean()),
        ],
        &["command", "source", "current", "firstOnPath", "pathCommands"],
    );
    let inventory = schema::object(
        &[("installations", schema::array(installation)), ("warnings", schema::array(schema::string()))],
        &["installations", "warnings"],
    );
    schema::root_object(
        &[
            ("channel", schema::enumeration(&values::<TrailInstallationChannel>())),
            ("directoryOnPath", schema::boolean()),
            ("firstOnPath", schema::string()),
            ("inventory", inventory),
            ("location", schema::string()),
            ("message", schema::string()),
            ("pathHint", schema::string()),
            ("state", schema::enumeration(&values::<TrailCommandLinkStatusState>())),
            ("target", schema::string()),
            ("targetExists", schema::boolean()),
            ("targetVersion", schema::string()),
        ],
        &["state", "directoryOnPath", "channel", "inventory"],
    )
}

pub(crate) fn get_command_link() -> Tool {
    Tool {
        name: "get_command_link".into(),
        title: "Get command link".into(),
        description: "List local Trail installations and show the current copy, the first command on PATH and the managed command target, as trail cli status does. Change a link with set_command_link. Follow link changes with wait_for_state_change topic commandLink.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("Get command link"),
        output_schema: Some(command_link_schema()),
        meta: None,
    }
}

pub(crate) fn set_command_link() -> Tool {
    Tool {
        name: "set_command_link".into(),
        title: "Set command link".into(),
        description: "Link this Trail as the terminal command (install), replace a link to another Trail (replace) or remove a link to this Trail or a missing copy (remove). Requires confirmation. Homebrew and the native Windows installer manage their own commands. Check PATH order with get_command_link.".into(),
        input_schema: schema::root_object(&[("operation", schema::described_enumeration("install, replace or remove.", &values::<TrailCommandLinkAction>()))], &["operation"]),
        annotations: support::mutating_annotations("Set command link", false, true),
        output_schema: Some(command_link_schema()),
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
    let mut summary = format!("Command link {}{target}.", report.state.as_str());
    for warning in &report.inventory.warnings {
        summary.push(' ');
        summary.push_str(warning);
    }
    answer(&summary.replace(char::is_control, "�"), report)
}
