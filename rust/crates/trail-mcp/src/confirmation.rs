//! Which tools need the person's yes, and what that adds to their schemas.

use serde_json::{Value, json};

/// The tools whose every operation erases something that does not come back.
pub const CONFIRMED_TOOLS: &[&str] = &[
    "delete_capture",
    "delete_microphone_preset",
    "forget_device",
    "delete_device",
    "discard_instance",
    "remove_platform_component",
    "restart_adb_server",
    "set_command_link",
    "prepare_device",
    "release_device",
    "take_over_device",
    "release_device_control",
    "enable_remote_access",
    "invite_network_sharing_device",
];

/// Tools in [`CONFIRMED_TOOLS`] whose effect is disruptive but not irreversible: the refusal says
/// what happens instead of "cannot be undone".
pub const REVERSIBLE_CONFIRMED_TOOLS: &[&str] = &[
    "remove_platform_component",
    "restart_adb_server",
    "set_command_link",
    "prepare_device",
    "release_device",
    "take_over_device",
    "release_device_control",
    "enable_remote_access",
    "invite_network_sharing_device",
];

/// A tool that confirms only some of its calls: those whose `argument` has one of `values`.
/// Disruptive, not irreversible.
pub struct ConfirmedOperations {
    pub tool: &'static str,
    pub argument: &'static str,
    pub values: &'static [&'static str],
}

pub const CONFIRMED_OPERATIONS: &[ConfirmedOperations] = &[
    ConfirmedOperations { tool: "pair_remote_client", argument: "operation", values: &["open_link", "allow"] },
    ConfirmedOperations { tool: "set_network_sharing", argument: "operation", values: &["enable", "add_domain"] },
];

/// The daemon decides which calls need confirmation, per call or per Session. `erase_app`,
/// `run_scenario` and `run_batch` need it only to erase app data on a physical device.
pub const DAEMON_CONFIRMED_TOOLS: &[&str] = &[
    "erase_app",
    "run_scenario",
    "run_batch",
    "set_location",
    "delete_location_place",
    "control_location_trip",
    "set_clipboard",
    "set_accessibility_settings",
    "restart_accessibility_service",
    "set_screen_reader",
    "perform_screen_reader_action",
];

/// Tools that declare `confirm: true` themselves and refuse without it on their own: no server
/// elicitation, no physical-device guidance text.
pub const SELF_CONFIRMED_TOOLS: &[&str] = &["start_platform_setup"];

pub const DAEMON_CONFIRMATION_GUIDANCE: &str =
    " On a physical device Trail may ask the person first; pass confirm: true only if they already agreed.";

pub const CONFIRM_ARGUMENT: &str = "confirm";
pub const CONFIRMATION_REQUIRED_CODE: &str = "confirmation_required";
pub const CONFIRMATION_DECLINED_CODE: &str = "confirmation_declined";
/// Nobody answered in time, or the person closed the question without choosing.
pub const CONFIRMATION_UNANSWERED_CODE: &str = "confirmation_unanswered";

/// Where the result says what the user decided: Claude Code shows the model the structured result,
/// not the text, so the decision rides in an optional `userDecision` field.
pub const USER_DECISION_KEY: &str = "userDecision";

/// Whether the tool's schema lists `confirm`.
pub fn takes_confirm_argument(tool_name: &str) -> bool {
    CONFIRMED_TOOLS.contains(&tool_name)
        || DAEMON_CONFIRMED_TOOLS.contains(&tool_name)
        || SELF_CONFIRMED_TOOLS.contains(&tool_name)
        || CONFIRMED_OPERATIONS.iter().any(|confirmed| confirmed.tool == tool_name)
}

/// The schema with `property` added wherever it lists properties, at the root and in each branch.
fn adding_property(mut schema: Value, name: &str, property: &Value) -> Value {
    if let Value::Object(root) = &mut schema {
        if let Some(Value::Object(properties)) = root.get_mut("properties") {
            properties.insert(name.into(), property.clone());
        }
        for combinator in ["oneOf", "anyOf"] {
            if let Some(Value::Array(branches)) = root.get_mut(combinator) {
                for branch in branches.iter_mut() {
                    *branch = adding_property(branch.take(), name, property);
                }
            }
        }
    }
    schema
}

/// The schema of a confirmed tool, with `confirm` added wherever it lists properties.
pub fn adding_confirm(schema: Value) -> Value {
    adding_property(
        schema,
        CONFIRM_ARGUMENT,
        &json!({
            "type": "boolean",
            "description": "true only after the user confirmed this; without it the call asks the user or answers confirmation_required.",
        }),
    )
}

pub fn adding_user_decision(schema: Value) -> Value {
    adding_property(
        schema,
        USER_DECISION_KEY,
        &json!({ "type": "string", "description": "What the user decided in the client." }),
    )
}
