use async_trait::async_trait;
use serde::Serialize;
use serde_json::json;
use trail_args::{Arg, arguments};
use trail_client::Refusal;
use trail_client::{NetworkBodyDecoder, NetworkDecodedBody};
use trail_client_models::{
    NetworkBodyReadResult, NetworkBodyReference, NetworkCondition, NetworkConditionProfile, NetworkConditionState,
    NetworkFlowQueryFilter, NetworkFlowQueryOperation, NetworkFlowQueryResult,
};

use crate::environment::{CommandEnvironment, NetworkBodyDirection};
use crate::trail_command_output::encoded;
use crate::*;

arguments! {
    /// Redacted flow summaries and details from the daemon's traffic ring.
    pub struct NetworkFlowsCommand {
        operation: String = Arg::argument().help("list, detail, or schema.").default_value("list"),
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        flow: Option<String> = Arg::option().help("Flow identity, for detail and schema."),
        limit: i64 = Arg::option().help("Most recent flows to list, 1 through 100.").default_value("20"),
        host: Option<String> = Arg::option().help("List only flows whose URL host contains this text (case-insensitive substring)."),
        method: Option<String> = Arg::option().help("List only flows with this HTTP method (case-insensitive, exact)."),
        status: Option<String> = Arg::option().help("List only flows with this status: a code (404) or a class (4xx, 5xx). Flows without a response never match."),
        route: Option<String> = Arg::option().help("List only flows whose URL path contains this route text (case-sensitive substring)."),
        device: Option<String> = Arg::option().help("Device that owns the traffic. Optional: the traffic id identifies its device."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkFlowsCommand {
    pub fn command() -> Command {
        Command::new("flows").about("List retained flows, read one flow, or report its body schemas.").parses::<Self>()
    }
}

arguments! {
    /// The retained request or response body of one flow.
    pub struct NetworkBodyCommand {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        flow: String = Arg::option().help("Flow identity."),
        direction: String = Arg::option().help("request or response.").default_value("response"),
        output: Option<String> = Arg::option().help("Write the body to this file instead of printing it."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        raw: bool = Arg::flag().help("Keep the bytes as captured; by default gzip, deflate and br bodies are decoded."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkBodyCommand {
    pub fn command() -> Command {
        Command::new("body").about("Read the retained request or response body of one flow.").parses::<Self>()
    }
}

arguments! {
    /// A HAR 1.2 archive of the traffic, written to a file.
    pub struct NetworkHARCommand {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        output: String = Arg::option().help("Destination .har file."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkHARCommand {
    pub fn command() -> Command {
        Command::new("har").about("Export the traffic as a HAR file.").parses::<Self>()
    }
}

/// Bandwidth, latency, loss, or offline shaping applied to one traffic's traffic.
pub struct NetworkConditionCommand;

impl NetworkConditionCommand {
    pub fn command() -> Command {
        Command::new("condition")
            .about("Read, apply, clear, or reconcile the network condition of a traffic.")
            .subcommand(NetworkConditionCommandStatus::command())
            .subcommand(NetworkConditionCommandApply::command())
            .subcommand(NetworkConditionCommandClear::command())
            .subcommand(NetworkConditionCommandReconcile::command())
    }
}

arguments! {
    pub struct NetworkConditionCommandStatus {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConditionCommandStatus {
    pub fn command() -> Command {
        Command::new("status").about("Read the network condition of a traffic.").parses::<Self>()
    }
}

arguments! {
    pub struct NetworkConditionCommandApply {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        profile: String = Arg::option().help("unlimited, wifi, 4g, 3g, edge, offline, or custom."),
        down: i64 = Arg::option().help("With custom: downlink in kbps (0 is unlimited).").default_value("0"),
        up: i64 = Arg::option().help("With custom: uplink in kbps (0 is unlimited).").default_value("0"),
        latency: i64 = Arg::option().help("With custom: added latency in milliseconds.").default_value("0"),
        loss: f64 = Arg::option().help("With custom: packet loss from 0 through 1.").default_value("0.0"),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConditionCommandApply {
    pub fn command() -> Command {
        Command::new("apply").about("Apply a preset profile or custom shaping to a traffic.").parses::<Self>()
    }
}

arguments! {
    pub struct NetworkConditionCommandClear {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConditionCommandClear {
    pub fn command() -> Command {
        Command::new("clear").about("Remove the network condition of a traffic.").parses::<Self>()
    }
}

arguments! {
    pub struct NetworkConditionCommandReconcile {
        traffic: String = Arg::option().help(help::TRAFFIC_IDENTITY),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConditionCommandReconcile {
    pub fn command() -> Command {
        Command::new("reconcile").about("Reapply the traffic's recorded network condition.").parses::<Self>()
    }
}

fn usage(message: &str) -> CommandFailure {
    CommandFailure::Usage(message.to_owned())
}

/// Says which encodings were undone, or why the bytes are still encoded.
fn network_body_encoding_note(decoded: &NetworkDecodedBody) -> String {
    if let Some(undecoded) = &decoded.undecoded_encoding {
        return format!(" (still {undecoded}-encoded: no decoder for it; pass --raw to silence this)");
    }
    if decoded.decoded_encodings.is_empty() {
        return String::new();
    }
    let incomplete = if decoded.incomplete { ", incomplete" } else { "" };
    format!(" (decoded {}{incomplete})", decoded.decoded_encodings.join(", "))
}

fn network_flows_text(result: &NetworkFlowQueryResult) -> String {
    let lines: Vec<String> = match result.operation {
        NetworkFlowQueryOperation::List => {
            if result.flows.is_empty() {
                return "No retained flows.".to_owned();
            }
            result
                .flows
                .iter()
                .map(|flow| {
                    let status = flow.status.map_or_else(|| "-".to_owned(), |status| status.to_string());
                    format!(
                        "{}\t{status}\t{}\t{}",
                        flow.flow_id,
                        flow.method.as_deref().unwrap_or("-"),
                        flow.url.as_deref().unwrap_or("-")
                    )
                })
                .collect()
        }
        NetworkFlowQueryOperation::Detail => result
            .events
            .iter()
            .map(|event| {
                let mut line = format!("{}\t{}", event.kind.as_str(), event.observed_at);
                if let Some(method) = &event.method {
                    line += &format!("\t{method}");
                }
                if let Some(url) = &event.url {
                    line += &format!("\t{url}");
                }
                if let Some(status) = event.status {
                    line += &format!("\t{status}");
                }
                if let Some(body) = &event.body {
                    line += &format!("\tbody {} bytes", body.byte_count);
                }
                if let Some(error) = &event.error_message {
                    line += &format!("\t{error}");
                }
                line
            })
            .collect(),
        NetworkFlowQueryOperation::Schema => result
            .schemas
            .iter()
            .map(|schema| {
                let available = if schema.schema_available { "schema available" } else { schema.reason.as_str() };
                format!("{}\t{}\t{available}", schema.direction.as_str(), schema.content_type.as_deref().unwrap_or("-"))
            })
            .collect(),
    };
    lines.join("\n")
}

#[async_trait]
impl TrailRun for NetworkFlowsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.flows";
        let operation = NetworkFlowQueryOperation::from_raw(&self.operation)
            .ok_or_else(|| usage("The operation must be list, detail, or schema."))?;
        let list = operation == NetworkFlowQueryOperation::List;
        if list != self.flow.is_none() {
            return Err(usage("--flow is required for detail and schema, and not accepted by list."));
        }
        let filter = NetworkFlowQueryFilter {
            host: self.host.clone(),
            method: self.method.clone(),
            status: self.status.clone(),
            route: self.route.clone(),
        };
        if !list && !filter.is_empty() {
            return Err(usage("--host, --method, --status and --route only apply to list."));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            // The traffic id identifies its device, so no selection is needed; an explicit
            // --device still pins it (and the daemon rejects a mismatch).
            let result = environment
                .network()
                .flows(
                    self.device.as_deref(),
                    &self.traffic,
                    operation.into(),
                    self.flow.as_deref(),
                    self.limit,
                    filter,
                )
                .await?;
            output.success(COMMAND, &result, self.json, &network_flows_text(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

/// What `--output` prints: where the body went.
#[derive(Serialize)]
struct NetworkBodyFile<'a> {
    #[serde(rename = "trafficId")]
    traffic_id: &'a str,
    #[serde(rename = "flowId")]
    flow_id: &'a str,
    direction: NetworkBodyDirection,
    path: &'a str,
    reference: &'a NetworkBodyReference,
}

/// The body as the command returns it: decoded unless `--raw`; `reference` always describes the
/// captured (encoded) bytes.
fn network_body_json(
    result: &NetworkBodyReadResult,
    bytes: &[u8],
    decoded: Option<&NetworkDecodedBody>,
) -> Operation<serde_json::Value> {
    let mut answered = result.clone();
    answered.data = bytes.to_vec();
    let mut value = encoded(&answered)?;
    value["decodedEncodings"] = json!(decoded.map(|body| body.decoded_encodings.as_slice()).unwrap_or_default());
    if let Some(undecoded) = decoded.and_then(|body| body.undecoded_encoding.as_ref()) {
        value["undecodedEncoding"] = json!(undecoded);
    }
    value["incomplete"] = json!(decoded.is_some_and(|body| body.incomplete));
    Ok(value)
}

#[async_trait]
impl TrailRun for NetworkBodyCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.body";
        let direction = match self.direction.as_str() {
            "request" => NetworkBodyDirection::Request,
            "response" => NetworkBodyDirection::Response,
            _ => return Err(usage("--direction must be request or response.")),
        };
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.network().body(&self.traffic, &self.flow, direction).await?;
            let reference = &result.reference;
            let decoded =
                (!self.raw).then(|| NetworkBodyDecoder::decode(&result.data, reference.content_encoding.as_deref()));
            let bytes = decoded.as_ref().map_or(result.data.as_slice(), |body| body.data.as_slice());
            let note = decoded.as_ref().map(network_body_encoding_note).unwrap_or_default();
            let truncated = if reference.truncated {
                format!(" (truncated: {} of {} bytes)", reference.captured_count, reference.byte_count)
            } else {
                String::new()
            };
            if let Some(destination) = &self.output {
                let destination = standardized_path(destination, &environment.current_directory());
                environment.write_file(bytes, &destination, self.force)?;
                let path = destination.display().to_string();
                let file = NetworkBodyFile {
                    traffic_id: &self.traffic,
                    flow_id: &self.flow,
                    direction,
                    path: &path,
                    reference,
                };
                let human = format!("Wrote {} bytes to {path}{truncated}{note}.", bytes.len());
                return output.success(COMMAND, &file, self.json, &human);
            }
            let human = match std::str::from_utf8(bytes) {
                Ok(text) => format!("{text}{truncated}"),
                Err(_) => {
                    format!("Binary body of {} bytes{truncated}{note}; pass --output to save it.", bytes.len())
                }
            };
            let payload = network_body_json(&result, bytes, decoded.as_ref())?;
            output.success(COMMAND, &payload, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[derive(Serialize)]
struct NetworkHARFile<'a> {
    #[serde(rename = "trafficId")]
    traffic_id: &'a str,
    path: &'a str,
    #[serde(rename = "byteCount")]
    byte_count: usize,
}

#[async_trait]
impl TrailRun for NetworkHARCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.har";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.network().har(&self.traffic).await?;
            let destination = standardized_path(&self.output, &environment.current_directory());
            environment.write_file(&result.data, &destination, self.force)?;
            let path = destination.display().to_string();
            let count = result.data.len();
            let file = NetworkHARFile { traffic_id: &self.traffic, path: &path, byte_count: count };
            let human = format!("Wrote the HAR of {} ({count} bytes) to {path}.", self.traffic);
            output.success(COMMAND, &file, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

pub(crate) fn network_condition_state_text(state: &NetworkConditionState) -> String {
    let condition = &state.condition;
    let shaping = match condition.profile {
        NetworkConditionProfile::Unlimited => "unlimited".to_owned(),
        NetworkConditionProfile::Offline => "offline".to_owned(),
        profile => format!(
            "{}: down {} kbps, up {} kbps, latency {} ms, loss {}",
            profile.as_str(),
            condition.down_kbps,
            condition.up_kbps,
            condition.latency_milliseconds,
            swift_double(condition.loss)
        ),
    };
    if state.app_connectivity_only == Some(true) {
        return format!("App connectivity of {}: {shaping}. The allowed local port is unaffected.", state.traffic_id);
    }
    format!("Network condition of {}: {shaping}.", state.traffic_id)
}

#[async_trait]
impl TrailRun for NetworkConditionCommandStatus {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.condition.status";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let state = environment.network().condition_state(&self.traffic).await?;
            output.success(COMMAND, &state, self.json, &network_condition_state_text(&state))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkConditionCommandClear {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.condition.clear";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let state = environment.network().clear_condition(&self.traffic).await?;
            output.success(COMMAND, &state, self.json, &network_condition_state_text(&state))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkConditionCommandReconcile {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.condition.reconcile";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let state = environment.network().reconcile_condition(&self.traffic).await?;
            output.success(COMMAND, &state, self.json, &network_condition_state_text(&state))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkConditionCommandApply {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.condition.apply";
        let profile = NetworkConditionProfile::from_raw(&self.profile)
            .ok_or_else(|| usage("--profile must be unlimited, wifi, 4g, 3g, edge, offline, or custom."))?;
        let condition = if profile == NetworkConditionProfile::Custom {
            NetworkCondition::new(profile, self.down, self.up, self.latency, self.loss, false)
        } else {
            NetworkCondition::preset(profile)
        }
        .map_err(|error| refused_before_running(environment, &Refusal::into_client(error)))?;
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let state = environment.network().apply_condition(&self.traffic, condition).await?;
            output.success(COMMAND, &state, self.json, &network_condition_state_text(&state))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
