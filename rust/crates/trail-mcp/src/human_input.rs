//! What Trail asks the person at the agent before or during a call: confirming an action that cannot
//! be undone, and choosing the device when more than one is running and the call named none.
//!
//! With a client that declared `elicitation`, the question goes to the person through it
//! (`elicitation/create`). Without one, an irreversible tool answers `confirmation_required` and
//! runs only when called again with `confirm: true`; an ambiguous device stays the daemon's
//! `device_ambiguous` error, which says how to name one.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use trail_base::THIS_HOST;

use async_trait::async_trait;
use serde_json::{Map, Value, json};
use trail_client::{TrailClientError, TrailRemoteAccessAction};
use trail_logging::{Area, LogValue, Logger};

use crate::client::TrailMcpClient;
use crate::confirmation::{
    CONFIRM_ARGUMENT, CONFIRMATION_DECLINED_CODE, CONFIRMATION_REQUIRED_CODE, CONFIRMED_OPERATIONS, CONFIRMED_TOOLS,
    REVERSIBLE_CONFIRMED_TOOLS,
};
use crate::result::{self, CallToolResult, ToolFailure, TrailMcpErrorPayload};
use crate::tool::Tool;
use crate::tool_context::structured;

static LOG: Logger = Logger::new(Area::Mcp, "server");

/// What restarting the adb server does to the computer's other programs.
pub const ADB_SERVER_RESTART_WARNING: &str = "Restarting the adb server disconnects other programs that use adb for about a second; they reconnect by themselves.";

/// The person's answer to a form.
#[derive(Debug, Clone, PartialEq)]
pub struct ElicitationAnswer {
    /// `accept`, `decline` or `cancel`.
    pub action: String,
    pub content: Map<String, Value>,
}

impl ElicitationAnswer {
    fn accepted(&self) -> bool {
        self.action == "accept"
    }
}

/// Puts a form in front of the person through the connected client.
#[async_trait]
pub trait Elicitor: Send + Sync {
    async fn elicit(&self, message: String, requested_schema: Value) -> Result<ElicitationAnswer, ToolFailure>;
}

/// Whether the connected client takes elicitation requests; set once from `initialize`.
#[derive(Debug, Default)]
pub struct ClientSupport(AtomicBool);

impl ClientSupport {
    pub fn record(&self, supports_elicitation: bool) {
        self.0.store(supports_elicitation, Ordering::Release);
    }

    pub fn supports_elicitation(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

#[derive(Debug)]
pub enum Gate {
    /// Run with these arguments; `note` says what the user decided, for the agent to read.
    Proceed {
        arguments: Map<String, Value>,
        note: Option<String>,
    },
    Answer(CallToolResult),
}

#[derive(Debug)]
pub enum DaemonConfirmation {
    /// The person said yes: call again with these arguments (`confirm: true`).
    Confirmed {
        arguments: Map<String, Value>,
        note: String,
    },
    Declined(CallToolResult),
}

/// The device the user picked: the arguments to call again with, and how the picker named it.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceChoice {
    pub arguments: Map<String, Value>,
    pub device_id: String,
    pub label: String,
}

impl DeviceChoice {
    /// What the agent reads: the device as the user saw it, and the id to pass next time.
    pub fn note(&self) -> String {
        format!("The user chose {} in the client; pass deviceId \"{}\" next time.", self.label, self.device_id)
    }
}

/// Whether this call needs the person's yes before it runs.
pub fn requires_confirmation(tool_name: &str, arguments: &Map<String, Value>) -> bool {
    if CONFIRMED_TOOLS.contains(&tool_name) {
        return true;
    }
    CONFIRMED_OPERATIONS.iter().any(|confirmed| {
        confirmed.tool == tool_name
            && arguments
                .get(confirmed.argument)
                .and_then(Value::as_str)
                .is_some_and(|value| confirmed.values.contains(&value))
    })
}

fn is_reversible(tool: &Tool) -> bool {
    REVERSIBLE_CONFIRMED_TOOLS.contains(&tool.name.as_str())
        || CONFIRMED_OPERATIONS.iter().any(|confirmed| confirmed.tool == tool.name)
}

fn irreversible_clause(tool: &Tool) -> &'static str {
    if is_reversible(tool) { "" } else { " This cannot be undone." }
}

/// What an irreversible call is about to do, in the words the person sees.
pub fn summary(tool: &Tool, arguments: &Map<String, Value>) -> String {
    let text = |key: &str| arguments.get(key).and_then(Value::as_str);
    let device = text("deviceId").map_or_else(String::new, |id| format!(" on {id}"));
    match tool.name.as_str() {
        "erase_app" => {
            let application = text("applicationId").unwrap_or("the selected application");
            match text("operation") {
                Some("reset") => format!("Erase the data of {application} and open it again{device}"),
                Some("clear_data") => format!("Erase the data of {application}{device}"),
                _ => format!("Uninstall {application} and its data{device}"),
            }
        }
        "delete_microphone_preset" => {
            let preset = text("presetId").unwrap_or("the selected preset");
            let app = text("applicationId").unwrap_or("the selected app");
            format!("Delete microphone preset {preset} for {app}")
        }
        "delete_capture" => {
            let ids: Vec<&str> = match arguments.get("captureIds").and_then(Value::as_array) {
                Some(ids) => ids.iter().filter_map(Value::as_str).collect(),
                None => text("captureId").into_iter().collect(),
            };
            match ids.as_slice() {
                [id] => format!("Delete Capture {id} from the gallery"),
                _ => format!("Delete {} Captures from the gallery", ids.len()),
            }
        }
        "take_over_device" => format!(
            "Take {} over from another Trail on {THIS_HOST}: that Trail's Session on it ends",
            text("deviceId").unwrap_or("the device")
        ),
        "release_device_control" => {
            format!("Release the active agent's exclusive control on {}", text("deviceId").unwrap_or("the device"))
        }
        "release_device" => format!(
            "Stop using {}: every other client of it (agents, CLI) is interrupted",
            text("deviceId").unwrap_or("the device")
        ),
        "forget_device" => format!(
            "Forget {}: Trail stops listing it until it is connected again",
            text("deviceId").unwrap_or("the device")
        ),
        "delete_device" => format!(
            "Delete {}: it is turned off if it is on and removed with its apps and data",
            text("deviceId").unwrap_or("the device")
        ),
        "enable_remote_access" => {
            format!("Let paired iPhones and iPads use the devices of {THIS_HOST} over the local network")
        }
        "pair_remote_client" => match text("requestId") {
            Some(request) => format!("Let the device of request {request} use the devices of {THIS_HOST}"),
            None => format!("Make a one-time link that pairs an iPhone or iPad with {THIS_HOST}"),
        },
        "invite_network_sharing_device" => {
            format!(
                "Make a one-time link that lets a device open the shared domains through {THIS_HOST}'s network and VPN"
            )
        }
        "set_network_sharing" => match text("domain") {
            Some(domain) => format!("Let added devices open {domain} through {THIS_HOST}'s network and VPN"),
            None => format!("Let added devices open the chosen domains through {THIS_HOST}'s network and VPN"),
        },
        "set_microphone" => {
            let input = text("input").map_or_else(String::new, |input| format!(" (input {input})"));
            format!("Play the real sound around {THIS_HOST}{input} into the microphone of the device{device}")
        }
        "restart_adb_server" => format!("Restart the adb server. {ADB_SERVER_RESTART_WARNING}"),
        "set_command_link" => match text("operation") {
            Some("remove") => "Remove the `trail` command link from the terminal folder",
            Some("replace") => "Point the terminal `trail` command to this Trail, replacing the link to another Trail",
            _ => "Link this Trail as the terminal `trail` command",
        }
        .to_owned(),
        _ => tool.display_title().to_owned(),
    }
}

/// Text a device chose for itself, as a question can carry it: one short line, without the
/// characters that hide or reorder what is around them.
fn told_by_device(text: &str) -> String {
    // Control characters, then Unicode's format characters and line and paragraph separators.
    let hides = |character: char| {
        character.is_control()
            || character == '"'
            || matches!(
                character,
                '\u{AD}'
                | '\u{600}'..='\u{605}'
                | '\u{61C}'
                | '\u{6DD}'
                | '\u{70F}'
                | '\u{890}'..='\u{891}'
                | '\u{8E2}'
                | '\u{180E}'
                | '\u{200B}'..='\u{200F}'
                | '\u{2028}'..='\u{202E}'
                | '\u{2060}'..='\u{2064}'
                | '\u{2066}'..='\u{206F}'
                | '\u{FEFF}'
                | '\u{FFF9}'..='\u{FFFB}'
                | '\u{110BD}'
                | '\u{110CD}'
                | '\u{13430}'..='\u{1343F}'
                | '\u{1BCA0}'..='\u{1BCA3}'
                | '\u{1D173}'..='\u{1D17A}'
                | '\u{E0001}'
                | '\u{E0020}'..='\u{E007F}'
            )
    };
    text.chars().filter(|character| !hides(*character)).take(64).collect()
}

fn refusal(code: &str, message: String) -> CallToolResult {
    result::error_result(&TrailMcpErrorPayload::new(code, message, false))
}

fn yes_no_schema(title: &str) -> Value {
    json!({
        "type": "object",
        "title": title,
        "properties": {
            (CONFIRM_ARGUMENT): { "type": "boolean", "title": "Yes, do it", "default": false },
        },
        "required": [CONFIRM_ARGUMENT],
    })
}

/// A device id as a Scenario's confirmation names it: a namespace and a percent-encoded key.
pub fn is_canonical_device_id(id: &str) -> bool {
    let Some((namespace, key)) = id.split_once(':') else {
        return false;
    };
    if !["ios-simulator", "ios-device", "android-emulator", "android-device"].contains(&namespace) {
        return false;
    }
    let mut bytes = key.bytes();
    let mut length = 0;
    while let Some(byte) = bytes.next() {
        let plain = byte.is_ascii_alphanumeric() || b"._~-".contains(&byte);
        let escaped = byte == b'%'
            && (0..2).all(|_| bytes.next().is_some_and(|digit| matches!(digit, b'0'..=b'9' | b'A'..=b'F')));
        if !plain && !escaped {
            return false;
        }
        length += 1;
    }
    length > 0
}

/// Whether a tool's input accepts `deviceId`.
pub fn accepts_device_id(schema: &Value) -> bool {
    let Value::Object(root) = schema else {
        return false;
    };
    if root.get("properties").and_then(Value::as_object).is_some_and(|properties| properties.contains_key("deviceId")) {
        return true;
    }
    ["oneOf", "anyOf"].iter().any(|combinator| {
        root.get(*combinator).and_then(Value::as_array).is_some_and(|branches| branches.iter().any(accepts_device_id))
    })
}

fn device_text<'a>(device: &'a Value, key: &str) -> &'a str {
    device.get(key).and_then(Value::as_str).unwrap_or("")
}

/// How the device picker names a device of the device list.
pub fn device_label(device: &Value) -> String {
    format!(
        "{} ({} {}, {})",
        device_text(device, "name"),
        device_text(device, "platform"),
        device_text(device, "environment"),
        device_text(device, "reference"),
    )
}

pub struct TrailMcpHumanInput {
    pub support: Arc<ClientSupport>,
    pub elicitor: Arc<dyn Elicitor>,
    pub client: Option<Arc<dyn TrailMcpClient>>,
}

impl TrailMcpHumanInput {
    /// What letting a waiting device in does, naming that device, for the person to know which one
    /// they allow. The code is the one the call carries: the daemon's own never reaches the agent.
    /// `None` for any other call and for a request that is not waiting.
    async fn waiting_device_summary(&self, tool: &Tool, arguments: &Map<String, Value>) -> Option<String> {
        let text = |key: &str| arguments.get(key).and_then(Value::as_str);
        if tool.name != "pair_remote_client" || text("operation") != Some("allow") {
            return None;
        }
        let request_id = text("requestId")?;
        let status = match self.client.as_ref()?.perform_remote_access(TrailRemoteAccessAction::Status).await {
            Ok(status) => status,
            Err(error) => {
                LOG.debug("The waiting device could not be read", &[("error.type", LogValue::error_type(&error))]);
                return None;
            }
        };
        let request = status.pending_requests.iter().find(|request| request.request_id == request_id)?;
        let origin =
            request.origin.as_deref().map_or_else(String::new, |origin| format!(", from {}", told_by_device(origin)));
        let code = text("code").map_or_else(String::new, |code| format!(", code {}", told_by_device(code)));
        Some(format!(
            "Let the device that calls itself \"{}\" ({}{origin}{code}) use the devices of {THIS_HOST}",
            told_by_device(&request.device_name),
            told_by_device(&request.device_model),
        ))
    }

    /// Lets an irreversible call through only once the person confirmed it; strips `confirm`.
    pub async fn confirm(&self, tool: &Tool, mut arguments: Map<String, Value>) -> Result<Gate, ToolFailure> {
        if !requires_confirmation(&tool.name, &arguments) {
            return Ok(Gate::Proceed { arguments, note: None });
        }
        if arguments.remove(CONFIRM_ARGUMENT) == Some(Value::Bool(true)) {
            return Ok(Gate::Proceed { arguments, note: None });
        }

        let summary = match self.waiting_device_summary(tool, &arguments).await {
            Some(summary) => summary,
            None => summary(tool, &arguments),
        };
        if !self.support.supports_elicitation() {
            return Ok(Gate::Answer(refusal(
                CONFIRMATION_REQUIRED_CODE,
                format!(
                    "{summary}.{} Ask the user to confirm it, then call {} again with the same arguments and confirm: true.",
                    irreversible_clause(tool),
                    tool.name
                ),
            )));
        }
        let message =
            if is_reversible(tool) { summary.clone() } else { format!("{summary}.{}", irreversible_clause(tool)) };
        let answer = self.elicitor.elicit(message, yes_no_schema(tool.display_title())).await?;
        if answer.accepted() && answer.content.get(CONFIRM_ARGUMENT) == Some(&Value::Bool(true)) {
            return Ok(Gate::Proceed {
                arguments,
                note: Some(format!("The user confirmed this in the client: {summary}.")),
            });
        }
        LOG.debug("The user did not confirm an irreversible Trail tool", &[("tool", LogValue::private(&tool.name))]);
        Ok(Gate::Answer(refusal(
            CONFIRMATION_DECLINED_CODE,
            format!(
                "The user did not confirm: {summary}. Nothing was changed; do not retry unless the user asks again."
            ),
        )))
    }

    /// The daemon answered `confirmation_required` (an effect on the device that Trail asks the
    /// person for, once per Session or every call). Asks through elicitation with the daemon's own
    /// `summary` and, on yes, gives the arguments to call again with `confirm: true`. `None` when the
    /// client cannot ask: the caller then returns the daemon's refusal, whose message and details
    /// already say what to confirm.
    pub async fn confirm_daemon_refusal(
        &self,
        tool: &Tool,
        error: &TrailClientError,
        arguments: &Map<String, Value>,
    ) -> Result<Option<DaemonConfirmation>, ToolFailure> {
        if !self.support.supports_elicitation() {
            return Ok(None);
        }
        let summary = error.detail_value("summary").unwrap_or(&error.message).to_owned();
        let every_call = error.detail_value("scope") == Some("everyCall");
        let answer = self.elicitor.elicit(summary.clone(), yes_no_schema(tool.display_title())).await?;
        if answer.accepted() && answer.content.get(CONFIRM_ARGUMENT) == Some(&Value::Bool(true)) {
            let mut confirmed = arguments.clone();
            confirmed.insert(CONFIRM_ARGUMENT.into(), Value::Bool(true));
            let scope = if every_call { "" } else { " It holds until this Session ends." };
            return Ok(Some(DaemonConfirmation::Confirmed {
                arguments: confirmed,
                note: format!("The user confirmed this in the client: {summary}.{scope}"),
            }));
        }
        LOG.debug("The user did not confirm a Trail operation", &[("tool", LogValue::private(&tool.name))]);
        Ok(Some(DaemonConfirmation::Declined(refusal(
            CONFIRMATION_DECLINED_CODE,
            format!(
                "The user did not confirm: {summary}. Nothing was changed; do not retry unless the user asks again."
            ),
        ))))
    }

    /// After `device_ambiguous` on a call that named no device: asks which device and gives the
    /// arguments to call again with, or `None` when nothing can be asked.
    pub async fn choose_device(
        &self,
        tool: &Tool,
        arguments: &Map<String, Value>,
    ) -> Result<Option<DeviceChoice>, ToolFailure> {
        let Some(client) = &self.client else {
            return Ok(None);
        };
        if !self.support.supports_elicitation()
            || arguments.contains_key("deviceId")
            || !accepts_device_id(&tool.input_schema)
        {
            return Ok(None);
        }
        let list = structured(&client.devices().await?)?;
        let started: Vec<&Value> = list
            .get("devices")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter(|device| device_text(device, "observedState") == "started")
            .collect();
        if started.len() <= 1 {
            return Ok(None);
        }
        let choices: Vec<Value> = started
            .iter()
            .map(|device| json!({ "const": device_text(device, "deviceId"), "title": device_label(device) }))
            .collect();
        let answer = self
            .elicitor
            .elicit(
                format!("More than one device is running. Which one should Trail use for {}?", tool.display_title()),
                json!({
                    "type": "object",
                    "properties": {
                        "deviceId": { "type": "string", "title": "Device", "oneOf": choices },
                    },
                    "required": ["deviceId"],
                }),
            )
            .await?;
        if !answer.accepted() {
            return Ok(None);
        }
        let Some(device_id) = answer.content.get("deviceId").and_then(Value::as_str) else {
            return Ok(None);
        };
        let Some(device) = started.iter().find(|device| device_text(device, "deviceId") == device_id) else {
            return Ok(None);
        };
        let mut arguments = arguments.clone();
        arguments.insert("deviceId".into(), device_id.into());
        Ok(Some(DeviceChoice { arguments, device_id: device_id.to_owned(), label: device_label(device) }))
    }
}

#[cfg(test)]
mod tests {
    use super::told_by_device;

    #[test]
    fn a_devices_own_text_loses_what_hides_or_reorders_it_and_stays_short() {
        assert_eq!(told_by_device("Ada\u{61C}\u{FEFF}\u{202E}\u{2028}\n\"'s iPhone"), "Ada's iPhone");
        assert_eq!(told_by_device(&"a".repeat(100)).len(), 64);
    }
}
