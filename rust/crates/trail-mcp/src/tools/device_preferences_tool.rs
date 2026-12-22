//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments};
use serde::Deserialize;
use trail_client_models::PhysicalDevicePreferences;

pub(crate) fn get_device_preferences() -> Tool {
    Tool {
        name: "get_device_preferences".into(),
        title: "Read physical device settings".into(),
        description: "Reads Trail's settings for physical devices: turnOnWirelessWhenPlugged (off by default). Change it with set_device_preferences.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("Read physical device settings"),
        output_schema: Some(schema::root_object(&[("turnOnWirelessWhenPlugged", schema::described_boolean("Trail turns on a device's Wi-Fi debugging as soon as it is plugged in."))], &["turnOnWirelessWhenPlugged"])),
        meta: None,
    }
}

pub(crate) fn set_device_preferences() -> Tool {
    Tool {
        name: "set_device_preferences".into(),
        title: "Change physical device settings".into(),
        description: "Sets turnOnWirelessWhenPlugged, the same as `trail devices wifi-on-plug on|off`. true makes Trail turn on Wi-Fi debugging, through the cable, on every physical device plugged in, now and later: it changes a setting on the device. false stops doing it and leaves each device's own Wi-Fi setting as it is. Returns the settings as they are now.".into(),
        input_schema: schema::root_object(&[("turnOnWirelessWhenPlugged", schema::described_boolean("true to turn Wi-Fi debugging on for plugged-in devices, false to stop."))], &["turnOnWirelessWhenPlugged"]),
        annotations: support::mutating_annotations("Change physical device settings", false, true),
        output_schema: Some(schema::root_object(&[("turnOnWirelessWhenPlugged", schema::described_boolean("Trail turns on a device's Wi-Fi debugging as soon as it is plugged in."))], &["turnOnWirelessWhenPlugged"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_device_preferences", read);
    handlers.tool("set_device_preferences", change);
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    told(&context.client.physical_device_preferences().await?)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    turn_on_wireless_when_plugged: bool,
}

async fn change(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["turnOnWirelessWhenPlugged"])?;
    let preferences =
        PhysicalDevicePreferences { turn_on_wireless_when_plugged: arguments.turn_on_wireless_when_plugged };
    told(&context.client.set_physical_device_preferences(preferences).await?)
}

fn told(preferences: &PhysicalDevicePreferences) -> ToolAnswer {
    let state = if preferences.turn_on_wireless_when_plugged { "on" } else { "off" };
    answer(&format!("wifi-on-plug: {state}"), preferences)
}
