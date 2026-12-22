//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use serde::Deserialize;
use serde_json::Value;
use trail_client_models::{
    TrailSimulatorHomeLayoutChange, TrailSimulatorMeasurement, TrailSimulatorProfile, TrailSimulatorProfileChange,
};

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
                    &[("evidence", schema::string()), ("feature", schema::string())],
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
        &["id", "group", "requires", "labels", "hidden", "absenceProves", "isDeviceFeature"],
    ))
}

fn heaviest_schema() -> Value {
    schema::array(schema::object(
        &[
            ("name", schema::string()),
            ("physicalFootprintBytes", schema::integer_range(Some(0), None)),
            ("pid", schema::integer_range(Some(0), None)),
        ],
        &["pid", "name", "physicalFootprintBytes"],
    ))
}

fn home_layout_schema() -> Value {
    schema::object(
        &[
            ("appleWidgets", schema::integer_range(Some(0), None)),
            ("appleWidgetsFootprintBytes", schema::integer_range(Some(0), None)),
            ("canRestore", schema::boolean()),
            ("pending", schema::enumeration(&["clear_apple_widgets", "restore"])),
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
                    &[("decidedAt", schema::string()), ("feature", schema::string()), ("reason", schema::string())],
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

pub(super) fn bind(handlers: &mut Handlers) {
    let change =
        ToolSplit::of(&["enable", "disable", "slim_now", "enable_all", "disable_all", "cancel_home_layout_change"]);
    let restore = ToolSplit::of(&["restore_stock", "reset", "clear_apple_widgets", "restore_home_layout"]);
    handlers.split("get_simulator_services", ToolSplit::of(&["catalog", "get", "measure"]), run);
    handlers.split("set_simulator_services", change, run);
    handlers.split("restore_simulator_services", restore, run);
}

#[derive(Clone, Copy)]
enum Operation {
    Catalog,
    Get,
    Feature { on: bool },
    SlimNow,
    RestoreStock,
    Reset,
    Measure,
    ClearAppleWidgets,
    RestoreHomeLayout,
    CancelHomeLayoutChange,
    All { on: bool },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    bundle_id: Option<String>,
    feature: Option<String>,
    reason: Option<String>,
    top_count: Option<i64>,
}

const MEGABYTE: u64 = 1_048_576;

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("catalog", Operation::Catalog, &[]),
            ("get", Operation::Get, &["deviceId", "bundleId"]),
            ("enable", Operation::Feature { on: true }, &["deviceId", "feature", "reason"]),
            ("disable", Operation::Feature { on: false }, &["deviceId", "feature", "reason"]),
            ("slim_now", Operation::SlimNow, &["deviceId"]),
            ("restore_stock", Operation::RestoreStock, &["deviceId"]),
            ("reset", Operation::Reset, &["deviceId"]),
            ("measure", Operation::Measure, &["deviceId", "topCount"]),
            ("clear_apple_widgets", Operation::ClearAppleWidgets, &["deviceId"]),
            ("restore_home_layout", Operation::RestoreHomeLayout, &["deviceId"]),
            ("cancel_home_layout_change", Operation::CancelHomeLayoutChange, &["deviceId"]),
            ("enable_all", Operation::All { on: true }, &["deviceId", "reason"]),
            ("disable_all", Operation::All { on: false }, &["deviceId", "reason"]),
        ],
        "Simulator services operation must be catalog, get, enable, disable, slim_now, restore_stock, reset, measure, clear_apple_widgets, restore_home_layout, cancel_home_layout_change, enable_all, or disable_all.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let named = arguments.device_id.as_deref();
    if let Operation::Catalog = operation {
        let catalog = context.client.simulator_profile_catalog().await?;
        let text = format!("Catalog v{}: {} features.", catalog.version, catalog.features.len());
        return answer(&text, &catalog);
    }
    if matches!(operation, Operation::Get) && named.is_none() && context.environment_device_id.is_none() {
        let profile = context.client.simulator_profile(None, None).await?;
        return answer(&summary(&profile), &profile);
    }
    let device = context.device(named)?;
    let reason = arguments.reason.unwrap_or_else(|| "agent".to_owned());
    let word = |on: bool| if on { "on" } else { "off" };
    let (change, text) = match operation {
        Operation::Catalog | Operation::Get => {
            let profile = context.client.simulator_profile(Some(&device), arguments.bundle_id.as_deref()).await?;
            return answer(&summary(&profile), &profile);
        }
        Operation::Measure => {
            let top = arguments.top_count.unwrap_or(0);
            let measurement = context.client.measure_simulator_profile(&device, top).await?;
            return answer(&measurement_summary(&measurement), &measurement);
        }
        Operation::Feature { on } => {
            let Some(feature) = arguments.feature else {
                return refuse("Turning a Simulator service on or off requires feature.");
            };
            let text = format!("{feature} is now {} on {device}.", word(on));
            let change = if on {
                TrailSimulatorProfileChange::EnableFeature { feature, reason }
            } else {
                TrailSimulatorProfileChange::DisableFeature { feature, reason }
            };
            (change, text)
        }
        Operation::SlimNow => (TrailSimulatorProfileChange::SlimNow, format!("Slimmed {device} in place.")),
        Operation::RestoreStock => {
            (TrailSimulatorProfileChange::RestoreStock, format!("Every service is back on {device} for this session."))
        }
        Operation::Reset => {
            (TrailSimulatorProfileChange::ResetDevice, format!("{device} follows the global Simulator profile again."))
        }
        Operation::ClearAppleWidgets => (
            TrailSimulatorProfileChange::ClearAppleWidgets,
            format!("Apple's widgets come off {device}'s home screen at the next boot Trail does; a copy is kept."),
        ),
        Operation::RestoreHomeLayout => (
            TrailSimulatorProfileChange::RestoreHomeLayout,
            format!("{device}'s home screen from before the clear comes back at the next boot Trail does."),
        ),
        Operation::CancelHomeLayoutChange => (
            TrailSimulatorProfileChange::CancelHomeLayoutChange,
            format!("The home screen change waiting on {device} was taken back."),
        ),
        Operation::All { on } => (
            TrailSimulatorProfileChange::SetAll { enabled: on, reason },
            format!("Every listed service is now {} on {device}.", word(on)),
        ),
    };
    let profile = context.client.change_simulator_profile(change, Some(&device)).await?;
    // These change many services at once, so their line also says where the device ended up.
    let text = match operation {
        Operation::SlimNow | Operation::All { .. } => format!("{text} {}", summary(&profile)),
        _ => text,
    };
    answer(&text, &profile)
}

fn summary(profile: &TrailSimulatorProfile) -> String {
    let mut text = if profile.slim_enabled { "Trail slims Simulators." } else { "Simulators run stock." }.to_owned();
    if let Some(state) = &profile.state {
        text += &format!(
            " {} is {} with {} services off.",
            profile.device_id.as_deref().unwrap_or("device"),
            state.condition.as_str(),
            state.effective_disabled.len()
        );
    }
    if !profile.notices.is_empty() {
        let features: Vec<&str> = profile.notices.iter().map(|notice| notice.feature.as_str()).collect();
        text += &format!(" Waiting on the person: {}.", features.join(", "));
    }
    let Some(layout) = &profile.home_layout else {
        return text;
    };
    match (layout.pending, layout.apple_widgets) {
        (Some(TrailSimulatorHomeLayoutChange::ClearAppleWidgets), _) => {
            text += " Apple's widgets come off the home screen at the next boot.";
        }
        (Some(TrailSimulatorHomeLayoutChange::Restore), _) => {
            text += " The home screen comes back at the next boot.";
        }
        (None, Some(count)) if count > 0 => {
            let holding = match layout.apple_widgets_footprint_bytes {
                Some(bytes) => format!(", holding {} MB", bytes / MEGABYTE),
                None => String::new(),
            };
            text += &format!(" {count} Apple widget(s) on the home screen{holding}; ask before clear_apple_widgets.");
        }
        (None, _) => {}
    }
    text
}

fn measurement_summary(measurement: &TrailSimulatorMeasurement) -> String {
    let device = &measurement.device_id;
    match measurement.process_count {
        Some(count) if measurement.booted => {
            let megabytes = measurement.physical_footprint_bytes.unwrap_or(0) / MEGABYTE;
            format!("{device}: {count} processes, {megabytes} MB.")
        }
        _ => format!("{device} is not booted."),
    }
}
