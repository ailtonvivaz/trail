//! Temporary, local app builds. A device ID is explicit even when the agent has a default device.
use serde::Deserialize;
use serde_json::Value;

use crate::arguments::decode;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments};
use crate::{common, schema, support};

fn item() -> Value {
    schema::object(
        &[
            ("deviceId", schema::string()),
            ("platform", schema::enumeration(&["ios", "android"])),
            ("applicationId", schema::string()),
            ("engine", schema::string()),
            ("version", schema::string()),
            ("state", schema::enumeration(&["ready", "discarding", "cleanupRequired"])),
            ("operations", schema::array(schema::string())),
            (
                "statusBar",
                schema::object(
                    &[
                        ("time", schema::string()),
                        ("style", schema::enumeration(&["automatic", "light", "dark"])),
                        ("tablet", schema::boolean()),
                        ("height", schema::integer_range(Some(18), Some(96))),
                        ("screenWidth", schema::integer_range(Some(200), Some(8192))),
                        ("screenHeight", schema::integer_range(Some(200), Some(8192))),
                    ],
                    &["time", "style", "tablet", "height", "screenWidth", "screenHeight"],
                ),
            ),
            ("deviceSound", schema::boolean()),
            ("loopbackPort", schema::integer_range(Some(1), Some(65535))),
            ("offline", schema::boolean()),
        ],
        &["deviceId", "platform", "applicationId", "engine", "version", "state", "offline", "operations"],
    )
}

fn single() -> Value {
    schema::root_object(&[("instance", item()), ("metadata", common::response_metadata())], &["instance", "metadata"])
}

fn list() -> Value {
    schema::root_object(
        &[("instances", schema::array(item())), ("metadata", common::response_metadata())],
        &["instances", "metadata"],
    )
}

fn selector() -> Value {
    schema::root_object(
        &[("deviceId", schema::described_string("The deviceId from open_instance or list_instances."))],
        &["deviceId"],
    )
}

pub(crate) fn open_instance() -> Tool {
    let title = "Open an app instance";
    let mut port = schema::integer_range(Some(1), Some(65535));
    port["description"] = "Allow this localhost port. Every other port of the host stays blocked.".into();
    Tool {
        name: "open_instance".into(), title: title.into(),
        description:"Runs one trusted local build with appsim or apksim. Use the returned deviceId for supported operations. Check list_instances before retrying an interrupted call.".into(),
        input_schema: schema::root_object(
            &[
                ("build", schema::described_string("Absolute path to an iOS Simulator .app or Android .apk.")),
                ("loopbackPort", port),
                ("offline", schema::described_boolean("Open the app without internet or local network access. Android apps are online by default. iOS apps are always offline and refuse false.")),
                ("foldable", schema::described_boolean("Use a foldable phone with an Android build.")),
                ("metro", schema::described_boolean("Load and inspect iOS development JavaScript from a trusted Metro server on loopbackPort.")),
                ("deviceSound", schema::described_boolean("Override video sound. On iOS, enable at launch to buffer supported app audio in memory for videos and live playback.")),
            ],
            &["build"]
        ),
        annotations:support::mutating_annotations(title,false,false),
        output_schema:Some(single()), meta:None,
    }
}

pub(crate) fn list_instances() -> Tool {
    let title = "List app instances";
    Tool {
        name: "list_instances".into(),
        title: title.into(),
        description: "Lists local app instances with their device IDs and supported operations.".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations(title),
        output_schema: Some(list()),
        meta: None,
    }
}

pub(crate) fn get_instance() -> Tool {
    let title = "Inspect an app instance";
    Tool {
        name: "get_instance".into(),
        title: title.into(),
        description: "Reads the app, engine, state and supported operations of one local instance.".into(),
        input_schema: selector(),
        annotations: support::read_only_annotations(title),
        output_schema: Some(single()),
        meta: None,
    }
}

pub(crate) fn discard_instance() -> Tool {
    let title = "Discard an app instance";
    Tool {
        name:"discard_instance".into(), title:title.into(),
        description:"Stops the instance and permanently deletes its temporary data. Returns the remaining instances. Needs the user's yes.".into(),
        input_schema:selector(), annotations:support::mutating_annotations(title,true,true),
        output_schema:Some(list()), meta:None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("open_instance", open);
    handlers.tool("list_instances", enumerate);
    handlers.tool("get_instance", get);
    handlers.tool("discard_instance", discard);
}

#[derive(Deserialize)]
struct Build {
    build: String,
    #[serde(rename = "loopbackPort")]
    loopback_port: Option<i64>,
    #[serde(rename = "deviceSound")]
    device_sound: Option<bool>,
    metro: Option<bool>,
    foldable: Option<bool>,
    offline: Option<bool>,
}

#[derive(Deserialize)]
struct Target {
    #[serde(rename = "deviceId")]
    device_id: String,
}

async fn open(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let Build { build, loopback_port, device_sound, metro, foldable, offline } =
        decode(arguments, &["build", "loopbackPort", "deviceSound", "metro", "foldable", "offline"])?;
    let options = trail_client_models::TrailInstanceOptions {
        loopback_port,
        device_sound,
        metro: metro.unwrap_or(false),
        foldable: foldable.unwrap_or(false),
        offline,
    };
    let result = context.client.open_instance(&build, options).await?;
    answer(&result.instance.summary(), &result)
}

async fn enumerate(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    let result = context.client.instances().await?;
    answer(&result.summary(), &result)
}

async fn get(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let Target { device_id } = decode(arguments, &["deviceId"])?;
    let result = context.client.instance(&device_id).await?;
    answer(&result.instance.summary(), &result)
}

async fn discard(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let Target { device_id } = decode(arguments, &["deviceId"])?;
    let result = context.client.discard_instance(&device_id).await?;
    answer(&format!("Discarded {device_id}."), &result)
}
