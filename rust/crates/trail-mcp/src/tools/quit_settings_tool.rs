//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments, refuse};
use crate::values::*;
use serde::Deserialize;
use trail_api as api;
use trail_client_models::TrailQuitSettings;

pub(crate) fn get_quit_settings() -> Tool {
    Tool {
        name: "get_quit_settings".into(),
        title: "Get Quit Settings".into(),
        description: "Reads what quitting Trail does, same as `trail quit-settings`: `keepInMenuBar` (true: Quit in Trail Desktop, ⌘Q, closes only the Desktop and Trail stays in the menu bar; false: it quits Trail completely) and `devicesOnQuit` (what happens to the devices Trail started when it quits completely: `ask`, `shutDown`, `keepRunning`).".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("Get Quit Settings"),
        output_schema: Some(schema::root_object(&[("devicesOnQuit", schema::enumeration(&values::<TrailQuitDevicesPolicy>())),("keepInMenuBar", schema::boolean())], &["keepInMenuBar","devicesOnQuit"])),
        meta: None,
    }
}

pub(crate) fn set_quit_settings() -> Tool {
    Tool {
        name: "set_quit_settings".into(),
        title: "Set Quit Settings".into(),
        description: "Changes what quitting Trail does, same as `trail quit-settings`. Pass `keepInMenuBar` and/or `devicesOnQuit` (`ask`: Trail Desktop asks; `shutDown`; `keepRunning`). Only change these when the person asks. Returns the settings after the change.".into(),
        input_schema: schema::root_object(&[("devicesOnQuit", schema::described_enumeration("The devices Trail started, when Trail quits completely.", &values::<TrailQuitDevicesPolicy>())),("keepInMenuBar", schema::described_boolean("True: ⌘Q closes only Trail Desktop. False: ⌘Q quits Trail completely."))], &[]),
        annotations: support::mutating_annotations("Set Quit Settings", false, true),
        output_schema: Some(schema::root_object(&[("devicesOnQuit", schema::enumeration(&values::<TrailQuitDevicesPolicy>())),("keepInMenuBar", schema::boolean())], &["keepInMenuBar","devicesOnQuit"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_quit_settings", read);
    handlers.tool("set_quit_settings", change);
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    told(&context.client.quit_settings().await?)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    keep_in_menu_bar: Option<bool>,
    devices_on_quit: Option<api::QuitDevicesPolicy>,
}

async fn change(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["keepInMenuBar", "devicesOnQuit"])?;
    if arguments.keep_in_menu_bar.is_none() && arguments.devices_on_quit.is_none() {
        return refuse("Pass keepInMenuBar, devicesOnQuit, or both.");
    }
    told(&context.client.change_quit_settings(arguments.keep_in_menu_bar, arguments.devices_on_quit).await?)
}

fn told(settings: &TrailQuitSettings) -> ToolAnswer {
    let quit = if settings.keep_in_menu_bar {
        "⌘Q closes only Trail Desktop; Trail stays in the menu bar"
    } else {
        "⌘Q quits Trail completely"
    };
    answer(&format!("{quit}; devices on quit: {}.", settings.devices_on_quit.as_str()), settings)
}
