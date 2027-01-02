//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    RegionalChangeResult, RegionalChanges, RegionalClock, RegionalTimeMode, RegionalTimeZone, Timestamp,
};

pub(crate) fn get_regional_settings() -> Tool {
    Tool {
        name: "get_regional_settings".into(),
        title: "Get language, region and time".into(),
        description: "Reads a Trail device's languages, region, time zone and time, and the time modes it takes. Change them with set_regional_settings.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("get")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("Get language, region and time"),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("sessionID", schema::string()),("settings", settings_schema())], &["deviceID","sessionID","generation","metadata","settings"])),
        meta: None,
    }
}

pub(crate) fn set_regional_settings() -> Tool {
    Tool {
        name: "set_regional_settings".into(),
        title: "Set language, region and time".into(),
        description: "Changes a Trail device's languages, region, time zone or time together. timeZone and time take \"automatic\". Check capabilities for time modes, read-only fields and restart effects. An app instance takes one language and reopens only that app. iOS Simulator can restart the home screen and reopen the selected app. Physical iPhone time zones are read-only (ios_device_time_zone_not_settable). Android devices apply changes live. Use dryRun to preview the effect.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"dryRun": schema::described_boolean("Say what would change and its effect; change nothing."),"languages": json!({"description": "Preferred languages, BCP 47, in order (pt-BR, en-US).","items": schema::bounded_string(64),"maxItems": 16,"type": "array"}),"operation": schema::constant_string("set"),"region": json!({"description": "ISO 3166-1 region (BR). iOS only.","maxLength": 8,"type": "string"}),"relaunchArguments": json!({"description": "Launch arguments the app under test reopens with.","items": schema::bounded_string(1024),"maxItems": 64,"type": "array"}),"time": json!({"description": "ISO 8601 with a zone (2026-12-24T23:59:00-03:00) or \"automatic\".","maxLength": 64,"type": "string"}),"timeMode": schema::described_enumeration("Where a custom time goes; default the device's only one.", &["statusBar","application","manual"]),"timeZone": json!({"description": "IANA zone (America/Sao_Paulo) or \"automatic\".","maxLength": 64,"type": "string"})}),"required": [],"type": "object"})),
        annotations: support::mutating_annotations("Set language, region and time", true, false),
        output_schema: Some(schema::root_object(&[("deviceID", schema::string()),("effect", schema::object(&[("relaunchesApplication", schema::boolean()),("restartsHomeScreen", schema::boolean())], &["restartsHomeScreen","relaunchesApplication"])),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("pending", schema::object(&[("clock", clock_schema()),("languages", schema::array(schema::string())),("region", schema::string()),("timeZone", schema::object(&[("automatic", schema::boolean()),("identifier", schema::string())], &[]))], &[])),("receipt", schema::object(&[("relaunchedApplicationID", schema::string()),("restartedHomeScreen", schema::boolean())], &["restartedHomeScreen"])),("sessionID", schema::string()),("settings", settings_schema())], &["deviceID","sessionID","generation","metadata","settings","pending","effect"])),
        meta: None,
    }
}

fn settings_schema() -> Value {
    schema::object(
        &[
            (
                "capabilities",
                schema::object(
                    &[
                        (
                            "applicationRelaunchFields",
                            schema::array(schema::enumeration(&["languages", "region", "timeZone", "applicationTime"])),
                        ),
                        (
                            "homeScreenRestartFields",
                            schema::array(schema::enumeration(&["languages", "region", "timeZone", "applicationTime"])),
                        ),
                        (
                            "platform",
                            schema::enumeration(&[
                                "iOSSimulator",
                                "androidEmulator",
                                "androidDevice",
                                "iOSDevice",
                                "iOSInstance",
                                "androidInstance",
                            ]),
                        ),
                        (
                            "readOnlyFields",
                            schema::array(schema::enumeration(&["languages", "region", "timeZone", "applicationTime"])),
                        ),
                        ("regionIsIndependent", schema::boolean()),
                        (
                            "supported",
                            schema::object(
                                &[
                                    (
                                        "languageRegions",
                                        schema::array(schema::object(
                                            &[
                                                ("language", schema::string()),
                                                ("regions", schema::array(schema::string())),
                                            ],
                                            &["language", "regions"],
                                        )),
                                    ),
                                    ("languages", schema::array(schema::string())),
                                    ("regions", schema::array(schema::string())),
                                    ("timeZones", schema::array(schema::string())),
                                ],
                                &[],
                            ),
                        ),
                        (
                            "timeModes",
                            schema::array(schema::enumeration(&["automatic", "statusBar", "application", "manual"])),
                        ),
                    ],
                    &[
                        "platform",
                        "regionIsIndependent",
                        "timeModes",
                        "homeScreenRestartFields",
                        "applicationRelaunchFields",
                    ],
                ),
            ),
            ("clock", clock_schema()),
            ("deviceTime", schema::string()),
            ("effectiveTimeZone", schema::string()),
            ("languages", schema::array(schema::string())),
            ("region", schema::string()),
            ("timeZone", schema::object(&[("automatic", schema::boolean()), ("identifier", schema::string())], &[])),
        ],
        &["languages", "timeZone", "effectiveTimeZone", "clock", "deviceTime", "capabilities"],
    )
}

fn clock_schema() -> Value {
    schema::object(
        &[
            ("customTime", schema::string()),
            ("mode", schema::enumeration(&["automatic", "statusBar", "application", "manual"])),
        ],
        &["mode"],
    )
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_regional_settings", ToolSplit::of(&["get"]), run);
    handlers.split("set_regional_settings", ToolSplit::of(&["set"]), run);
}

const AUTOMATIC: &str = "automatic";

#[derive(Clone, Copy)]
enum Operation {
    Get,
    Set,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    languages: Option<Vec<String>>,
    region: Option<String>,
    time_zone: Option<String>,
    time: Option<String>,
    time_mode: Option<String>,
    relaunch_arguments: Option<Vec<String>>,
    dry_run: Option<bool>,
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("get", Operation::Get, &["deviceId"]),
            (
                "set",
                Operation::Set,
                &["deviceId", "languages", "region", "timeZone", "time", "timeMode", "relaunchArguments", "dryRun"],
            ),
        ],
        "Regional operation must be get or set.",
    )?;
    let mut arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    match operation {
        Operation::Get => {
            let output = context.client.regional_settings(&device).await?;
            answer(&format!("Read language, region and time of {}.", output.device_id), &output)
        }
        Operation::Set => {
            let relaunch = arguments.relaunch_arguments.take().unwrap_or_default();
            let dry_run = arguments.dry_run == Some(true);
            let changes = changes(&context, &device, arguments).await?;
            let output = if dry_run {
                context.client.preview_regional_changes(&device, &changes).await?
            } else {
                context.client.apply_regional_changes(&device, &changes, &relaunch).await?
            };
            answer(&summary(&output), &output)
        }
    }
}

async fn changes(context: &ToolContext, device: &str, arguments: Arguments) -> Result<RegionalChanges, ToolFailure> {
    let custom_time = arguments.time.as_deref().filter(|time| *time != AUTOMATIC);
    if arguments.time_mode.is_some() && custom_time.is_none() {
        return refuse("timeMode needs a custom time.");
    }
    let clock = match (&arguments.time, custom_time) {
        (None, _) => None,
        (Some(_), None) => Some(RegionalClock::AUTOMATIC),
        (Some(_), Some(time)) => {
            let Some(time) = Timestamp::parse(time) else {
                return refuse("time takes ISO 8601 with a zone (2026-12-24T23:59:00-03:00) or \"automatic\".");
            };
            let settings = context.client.regional_settings(device).await?.settings;
            let modes: Vec<RegionalTimeMode> =
                settings.capabilities.time_modes.into_iter().filter(RegionalTimeMode::uses_custom_time).collect();
            let mode = custom_mode(arguments.time_mode.as_deref(), &modes)?;
            Some(RegionalClock { mode, custom_time: Some(time) })
        }
    };
    let changes = RegionalChanges {
        languages: arguments.languages,
        region: arguments.region,
        time_zone: arguments.time_zone.map(|zone| match zone.as_str() {
            AUTOMATIC => RegionalTimeZone::Automatic,
            _ => RegionalTimeZone::Identifier(zone),
        }),
        clock,
    };
    if changes.is_empty() {
        return refuse("set takes at least one of languages, region, timeZone or time.");
    }
    Ok(changes)
}

/// The only custom time mode of the device, or the one the call names among several.
fn custom_mode(name: Option<&str>, modes: &[RegionalTimeMode]) -> Result<RegionalTimeMode, ToolFailure> {
    if modes.is_empty() {
        return Err(TrailClientError::new(
            TrailClientErrorCode::CapabilityUnavailable,
            "This device keeps automatic time; it takes no custom time.",
        )
        .into());
    }
    let names: Vec<&str> = modes.iter().map(|mode| mode.as_str()).collect();
    let names = names.join(" or ");
    match (name, modes) {
        (Some(name), _) => match RegionalTimeMode::from_raw(name).filter(|mode| modes.contains(mode)) {
            Some(mode) => Ok(mode),
            None => refuse(format!("This device takes timeMode {names}.")),
        },
        (None, [only]) => Ok(*only),
        (None, _) => refuse(format!("Choose timeMode {names}.")),
    }
}

fn summary(output: &RegionalChangeResult) -> String {
    let device = &output.device_id;
    if output.pending.is_empty() {
        return format!("Nothing to change on {device}: it already has it.");
    }
    let Some(receipt) = &output.receipt else {
        return format!(
            "Would change {device}; restarts home screen: {}, reopens app: {}.",
            output.effect.restarts_home_screen, output.effect.relaunches_application
        );
    };
    let mut text = format!("Changed {device}.");
    if receipt.restarted_home_screen {
        text += " Home screen restarted.";
    }
    if let Some(application) = &receipt.relaunched_application_id {
        text += &format!(" Reopened {application}.");
    }
    text
}
