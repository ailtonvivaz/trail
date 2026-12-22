//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;
use serde_json::Value;

pub(crate) fn get_simulator_services() -> Tool {
    Tool {
        name: "get_simulator_services".into(),
        title: "Get Simulator system services".into(),
        description: "Reads the system services Trail runs an iOS Simulator with: catalog, get, measure. A lean Simulator has services off on purpose, which is why an action can come back as simulator_feature_disabled naming a feature: report which feature is off and what it blocks, and change it with set_simulator_services only after the person says yes.\n\nget with bundleId also reads what that installed app declares (application): a feature it declares is one it uses; a feature whose absenceProves is true and that it does not declare is one it does not use. get also reports Apple's widgets on the home screen (homeLayout), with what their processes hold while the device runs.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("operation", schema::constant_string("catalog"))], &["operation"]),schema::object(&[("bundleId", schema::string()),("deviceId", support::device_id_schema()),("operation", schema::constant_string("get"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("measure")),("topCount", schema::integer_range(Some(0), None))], &["operation"])]),
        annotations: support::read_only_annotations("Get Simulator system services"),
        output_schema: Some(schema::root_object(&[("application", application_schema()),("booted", schema::boolean()),("deviceID", schema::string()),("features", features_schema()),("heaviest", heaviest_schema()),("homeLayout", home_layout_schema()),("hostLoadAverage1m", schema::number()),("hostSwapUsedBytes", schema::integer_range(Some(0), None)),("notices", notices_schema()),("physicalFootprintBytes", schema::integer_range(Some(0), None)),("processCount", schema::integer_range(Some(0), None)),("settings", settings_schema()),("slimEnabled", schema::boolean()),("state", state_schema()),("validatedRuntimeBuilds", schema::array(schema::string())),("version", schema::integer_range(Some(0), None))], &[])),
        meta: None,
    }
}

pub(crate) fn set_simulator_services() -> Tool {
    Tool {
        name: "set_simulator_services".into(),
        title: "Set Simulator system services".into(),
        description: "Changes the system services Trail runs an iOS Simulator with. Ask the person before turning anything on or off: it changes how their Simulator behaves and is their call, not yours. Use enable only after they say yes. A slim Simulator runs with every listed feature off except the ones turned on; enable_all and disable_all switch them all, and hidden features stay off. cancel_home_layout_change takes back a pending widget clear before the next boot.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("feature", schema::string()),("operation", schema::constant_string("enable")),("reason", schema::string())], &["operation","feature"]),schema::object(&[("deviceId", support::device_id_schema()),("feature", schema::string()),("operation", schema::constant_string("disable")),("reason", schema::string())], &["operation","feature"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("slim_now"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("cancel_home_layout_change"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("enable_all")),("reason", schema::string())], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("disable_all")),("reason", schema::string())], &["operation"])]),
        annotations: support::mutating_annotations("Set Simulator system services", false, false),
        output_schema: Some(schema::root_object(&[("application", application_schema()),("booted", schema::boolean()),("deviceID", schema::string()),("features", features_schema()),("heaviest", heaviest_schema()),("homeLayout", home_layout_schema()),("hostLoadAverage1m", schema::number()),("hostSwapUsedBytes", schema::integer_range(Some(0), None)),("notices", notices_schema()),("physicalFootprintBytes", schema::integer_range(Some(0), None)),("processCount", schema::integer_range(Some(0), None)),("settings", settings_schema()),("slimEnabled", schema::boolean()),("state", state_schema()),("validatedRuntimeBuilds", schema::array(schema::string())),("version", schema::integer_range(Some(0), None))], &[])),
        meta: None,
    }
}

pub(crate) fn restore_simulator_services() -> Tool {
    Tool {
        name: "restore_simulator_services".into(),
        title: "Restore Simulator system services".into(),
        description: "Puts the Simulator's system services back: restore_stock returns them to Apple's stock set, reset clears Trail's choices. Clearing Apple's widgets edits the person's own home screen, so offer it and use clear_apple_widgets only after they say yes; it lands at the next boot Trail does, and restore_home_layout puts the copy back after. The wallpaper picker's gallery goes with the wallpaper feature: off, Trail ends the wallpapers the lock screen does not show and writes nothing.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("restore_stock"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("reset"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("clear_apple_widgets"))], &["operation"]),schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("restore_home_layout"))], &["operation"])]),
        annotations: support::mutating_annotations("Restore Simulator system services", true, false),
        output_schema: Some(schema::root_object(&[("application", application_schema()),("booted", schema::boolean()),("deviceID", schema::string()),("features", features_schema()),("heaviest", heaviest_schema()),("homeLayout", home_layout_schema()),("hostLoadAverage1m", schema::number()),("hostSwapUsedBytes", schema::integer_range(Some(0), None)),("notices", notices_schema()),("physicalFootprintBytes", schema::integer_range(Some(0), None)),("processCount", schema::integer_range(Some(0), None)),("settings", settings_schema()),("slimEnabled", schema::boolean()),("state", state_schema()),("validatedRuntimeBuilds", schema::array(schema::string())),("version", schema::integer_range(Some(0), None))], &[])),
        meta: None,
    }
}

fn application_schema() -> Value {
    schema::object(
        &[
            ("bundleID", schema::string()),
            (
                "features",
                schema::array(schema::object(
                    &[
                        ("evidence", schema::string()),
                        ("feature", schema::string()),
                    ],
                    &["feature", "evidence"],
                )),
            ),
        ],
        &["bundleID", "features"],
    )
}

fn features_schema() -> Value {
    schema::array(schema::object(
        &[
            ("absenceProves", schema::boolean()),
            ("group", schema::string()),
            ("hidden", schema::boolean()),
            ("id", schema::string()),
            ("isDeviceFeature", schema::boolean()),
            ("labels", schema::array(schema::string())),
            ("requires", schema::array(schema::string())),
        ],
        &[
            "id",
            "group",
            "requires",
            "labels",
            "hidden",
            "absenceProves",
            "isDeviceFeature",
        ],
    ))
}

fn heaviest_schema() -> Value {
    schema::array(schema::object(
        &[
            ("name", schema::string()),
            (
                "physicalFootprintBytes",
                schema::integer_range(Some(0), None),
            ),
            ("pid", schema::integer_range(Some(0), None)),
        ],
        &["pid", "name", "physicalFootprintBytes"],
    ))
}

fn home_layout_schema() -> Value {
    schema::object(
        &[
            ("appleWidgets", schema::integer_range(Some(0), None)),
            (
                "appleWidgetsFootprintBytes",
                schema::integer_range(Some(0), None),
            ),
            ("canRestore", schema::boolean()),
            (
                "pending",
                schema::enumeration(&["clear_apple_widgets", "restore"]),
            ),
        ],
        &["canRestore"],
    )
}

fn notices_schema() -> Value {
    schema::array(schema::object(
        &[
            ("bundleID", schema::string()),
            ("evidence", schema::string()),
            ("feature", schema::string()),
            ("origin", schema::enumeration(&["action", "application"])),
            ("raisedAt", schema::string()),
        ],
        &["feature", "origin", "evidence", "raisedAt"],
    ))
}

fn settings_schema() -> Value {
    schema::object(
        &[
            ("disabledFeatures", schema::array(schema::string())),
            ("enabledFeatures", schema::array(schema::string())),
            ("keepLabels", schema::array(schema::string())),
            ("slimEnabled", schema::boolean()),
        ],
        &["slimEnabled"],
    )
}

fn state_schema() -> Value {
    schema::object(
        &[
            ("catalogVersion", schema::integer_range(Some(0), None)),
            (
                "condition",
                schema::enumeration(&[
                    "stock",
                    "slim",
                    "undoing",
                    "ineffective",
                    "unsupported-runtime",
                    "foreign-overrides",
                ]),
            ),
            ("desiredDisabled", schema::array(schema::string())),
            ("effectiveDisabled", schema::array(schema::string())),
            (
                "liveEnabledFeatures",
                schema::array(schema::object(
                    &[
                        ("decidedAt", schema::string()),
                        ("feature", schema::string()),
                        ("reason", schema::string()),
                    ],
                    &["feature", "reason", "decidedAt"],
                )),
            ),
            ("lost", schema::array(schema::string())),
            ("missingInRuntime", schema::array(schema::string())),
            ("phase", schema::enumeration(&["boot", "live"])),
            ("runningButDisabled", schema::array(schema::string())),
            ("runtimeBuild", schema::string()),
        ],
        &["condition", "catalogVersion", "runtimeBuild"],
    )
}
