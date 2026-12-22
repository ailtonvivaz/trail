//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;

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
