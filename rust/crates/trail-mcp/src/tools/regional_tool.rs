//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use serde_json::Value;
use serde_json::json;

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
        description: "Changes a Trail device's languages, region, time zone or time together. timeZone and time take \"automatic\". iOS restarts the home screen for language, region or zone and reopens the app under test when it was open (receipt says so); its clock is the Mac's, so a custom time goes on the status bar (timeMode statusBar). Android applies live (timeMode manual). A physical iPhone takes one language (restarts the home screen), the region at once; its time zone is read only (any timeZone change is refused with reason ios_device_time_zone_not_settable, before anything is written; capabilities.readOnlyFields lists timeZone). dryRun: effect only, nothing changes.".into(),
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
                            schema::array(schema::enumeration(&[
                                "languages",
                                "region",
                                "timeZone",
                                "applicationTime",
                            ])),
                        ),
                        (
                            "homeScreenRestartFields",
                            schema::array(schema::enumeration(&[
                                "languages",
                                "region",
                                "timeZone",
                                "applicationTime",
                            ])),
                        ),
                        (
                            "platform",
                            schema::enumeration(&[
                                "iOSSimulator",
                                "androidEmulator",
                                "androidDevice",
                                "iOSDevice",
                            ]),
                        ),
                        (
                            "readOnlyFields",
                            schema::array(schema::enumeration(&[
                                "languages",
                                "region",
                                "timeZone",
                                "applicationTime",
                            ])),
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
                            schema::array(schema::enumeration(&[
                                "automatic",
                                "statusBar",
                                "application",
                                "manual",
                            ])),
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
            (
                "timeZone",
                schema::object(
                    &[
                        ("automatic", schema::boolean()),
                        ("identifier", schema::string()),
                    ],
                    &[],
                ),
            ),
        ],
        &[
            "languages",
            "timeZone",
            "effectiveTimeZone",
            "clock",
            "deviceTime",
            "capabilities",
        ],
    )
}

fn clock_schema() -> Value {
    schema::object(
        &[
            ("customTime", schema::string()),
            (
                "mode",
                schema::enumeration(&["automatic", "statusBar", "application", "manual"]),
            ),
        ],
        &["mode"],
    )
}
