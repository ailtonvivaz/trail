//! What every published tool promises clients, whatever file declares it.

use std::collections::BTreeSet;

use serde_json::{Value, json};
use trail_mcp::catalog::{self, ALWAYS_LOAD_METADATA_KEY, ALWAYS_LOAD_TOOL_NAMES};
use trail_mcp::tool_context::{Handlers, ToolContext, ToolSplit, answer};

use crate::tools::daemon::{FakeDaemon, Handlers as Scripts, tool};

/// Tools whose operations include deleting something saved. The input verbs (tap, fill, ...) are
/// writes, not destructive.
const DESTRUCTIVE: [&str; 14] = [
    "erase_app",
    "run_scenario",
    "run_batch",
    "delete_capture",
    "forget_device",
    "delete_device",
    "discard_instance",
    "remove_platform_component",
    "delete_deep_link",
    "delete_microphone_preset",
    "delete_location_place",
    "reset_permissions",
    "restore_simulator_services",
    // revoke forgets a pairing for good.
    "remove_remote_client",
];

/// Tools that are destructive for their effect on other clients or on the device, not for deleting
/// something saved: an operation interrupts every other client of the device or leaves a change on it
/// that Trail does not restore.
const INTERRUPTING: [&str; 16] = [
    "reset_camera_runtime",
    "prepare_device",
    "release_device",
    "release_device_control",
    "take_over_device",
    "disconnect_device",
    "restart_adb_server",
    "stop_device",
    "cancel_platform_setup",
    "set_clipboard",
    "disable_remote_access",
    "disable_network_sharing",
    "set_network_sharing",
    "set_accessibility_settings",
    "restart_accessibility_service",
    "set_regional_settings",
];

#[test]
fn running_a_scenario_advertises_data_erasure_and_takes_confirm() {
    let scenario = tool("run_scenario");
    assert!(scenario.annotations.destructive_hint);
    assert!(!scenario.annotations.idempotent_hint);
    assert!(scenario.description.contains("erase_app"));
    assert!(trail_mcp::confirmation::takes_confirm_argument("run_scenario"));
}

#[test]
fn app_instances_are_explicit_and_only_discard_erases_data() {
    for name in ["open_instance", "get_instance", "list_instances", "discard_instance"] {
        let item = tool(name);
        assert_eq!(item.annotations.read_only_hint, matches!(name, "get_instance" | "list_instances"));
        assert_eq!(item.annotations.destructive_hint, name == "discard_instance");
        assert_eq!(trail_mcp::confirmation::takes_confirm_argument(name), name == "discard_instance");
        assert!(!ALWAYS_LOAD_TOOL_NAMES.contains(&name));
        assert_eq!(trail_mcp::toolsets::toolset_containing(name), Some(trail_mcp::TrailToolset::Device));
    }
    let open = tool("open_instance");
    let port = &open.input_schema["properties"]["loopbackPort"];
    assert_eq!(port["minimum"], 1);
    assert_eq!(port["maximum"], 65535);
    assert_eq!(open.input_schema["required"], serde_json::json!(["build"]));
    let fields = &open.output_schema.as_ref().unwrap()["properties"]["instance"]["properties"];
    assert_eq!(fields["loopbackPort"]["maximum"], 65535);
    assert_eq!(open.input_schema["properties"]["deviceSound"]["type"], "boolean");
    assert_eq!(fields["deviceSound"]["type"], "boolean");
    assert_eq!(open.input_schema["properties"]["metro"]["type"], "boolean");
    assert_eq!(fields["statusBar"]["properties"]["time"]["type"], "string");
    assert!(!open.annotations.idempotent_hint);
    assert!(tool("discard_instance").annotations.idempotent_hint);
}

#[test]
fn every_tool_acts_on_a_local_device() {
    for tool in catalog::current() {
        assert!(!tool.annotations.open_world_hint, "{}", tool.name);
    }
}

#[test]
fn a_read_only_tool_never_deletes_and_only_the_approved_tools_are_destructive() {
    let tools = catalog::current();
    for tool in &tools {
        if tool.annotations.read_only_hint {
            assert!(!tool.annotations.destructive_hint, "{}", tool.name);
        }
    }
    let destructive: BTreeSet<&str> =
        tools.iter().filter(|tool| tool.annotations.destructive_hint).map(|tool| tool.name.as_str()).collect();
    let approved: BTreeSet<&str> = DESTRUCTIVE.into_iter().chain(INTERRUPTING).collect();
    assert_eq!(destructive, approved);
}

#[test]
fn full_page_screenshots_report_the_effects_of_scrolling() {
    let capture = tool("take_full_page_screenshot");
    assert!(!capture.annotations.read_only_hint);
    assert!(!capture.annotations.idempotent_hint);
    assert!(!capture.annotations.destructive_hint);
    assert!(capture.description.contains("seen"));
    assert!(capture.description.contains("screen stays where capture stops"));
}

#[test]
fn every_reading_tool_is_read_only() {
    let prefixes = ["get_", "list_", "probe_", "wait_for_"];
    for tool in catalog::current() {
        let name = tool.name.as_str();
        if ["snapshot", "take_screenshot"].contains(&name) || prefixes.iter().any(|prefix| name.starts_with(prefix)) {
            assert!(tool.annotations.read_only_hint, "{name}");
        }
    }
}

#[test]
fn descriptions_and_instructions_fit_what_clients_show_the_model() {
    // A client may cut a description loaded upfront, and the server instructions, at 4,096
    // characters; the model never sees the rest.
    for tool in catalog::current() {
        let length = tool.description.chars().count();
        assert!(length > 0, "{} has no description", tool.name);
        assert!(length <= 4_096, "{} description is {length} characters", tool.name);
    }
    assert!(trail_mcp::instructions::INSTRUCTIONS.chars().count() <= 4_096);
}

#[test]
fn only_the_core_loop_tools_ask_to_be_loaded_upfront() {
    for tool in catalog::current() {
        let always = tool.meta.as_ref().and_then(|meta| meta.get(ALWAYS_LOAD_METADATA_KEY));
        let expected = ALWAYS_LOAD_TOOL_NAMES.contains(&tool.name.as_str()).then_some(Value::Bool(true));
        assert_eq!(always, expected.as_ref(), "{}", tool.name);
    }
}

#[tokio::test]
async fn a_single_operation_split_fills_the_operation_and_others_reject_what_they_do_not_own() {
    let context = ToolContext::new(FakeDaemon::new(Scripts::default()), None);
    let mut handlers = Handlers::new(context);
    let splits: [(&'static str, &'static [&'static str]); 2] =
        [("trail_sample_info", &["read"]), ("trail_sample", &["write", "erase"])];
    for (name, operations) in splits {
        handlers.split(name, ToolSplit::of(operations), |_, arguments| async move {
            answer(arguments["operation"].as_str().unwrap(), &json!({}))
        });
    }
    let published = |name: &str| {
        let mut published = tool("snapshot");
        published.name = name.to_owned();
        published
    };
    let info = handlers.take(&published("trail_sample_info"));
    let change = handlers.take(&published("trail_sample"));

    let filled = info.call(serde_json::Map::new()).await.unwrap();
    assert_eq!(serde_json::to_value(&filled.content).unwrap(), json!([{ "type": "text", "text": "read" }]));

    for (handler, operation, message) in [
        (change, "read", "trail_sample operation must be one of: write, erase."),
        (info, "erase", "trail_sample_info operation must be one of: read."),
    ] {
        let mut arguments = serde_json::Map::new();
        arguments.insert("operation".into(), operation.into());
        match handler.call(arguments).await {
            Err(trail_mcp::result::ToolFailure::Arguments(error)) => assert_eq!(error.message, message),
            other => panic!("expected a refusal: {other:?}"),
        }
    }
}
