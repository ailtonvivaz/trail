//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::support::absolute_path;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse};
use crate::values::*;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use tokio::io::AsyncWriteExt as _;
use trail_base::this_host;
use trail_client::{NetworkBodyDecoder, TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    NetworkBodyDirection, NetworkBodyReadResult, NetworkBodyReference, NetworkCondition, NetworkConditionProfile,
};
use trail_logging::{Area, LogValue, Logger};

pub(crate) fn get_network_condition() -> Tool {
    Tool {
        name: "get_network_condition".into(),
        title: "Get Network condition".into(),
        description: "Reads the bandwidth, latency, loss, or offline condition of one Network traffic. Change it with set_network_condition.".into(),
        input_schema: schema::root_object(&[("operation", schema::constant_string("status")),("trafficId", schema::string())], &["trafficId"]),
        annotations: support::read_only_annotations("Get Network condition"),
        output_schema: Some(schema::root_object(&[("appConnectivityOnly", schema::boolean()),("condition", condition_schema()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("trafficId", schema::string())], &["trafficId","condition","generation","metadata"])),
        meta: None,
    }
}

pub(crate) fn set_network_condition() -> Tool {
    Tool {
        name: "set_network_condition".into(),
        title: "Set Network condition".into(),
        description: "Applies, clears, or reconciles the bandwidth, latency, loss, or offline condition of one Network traffic. Use wifi, 4g, 3g, edge, offline, unlimited or custom. App connectivity supports offline and unlimited only. The allowed local port is unaffected.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("downKbps", schema::integer_range(Some(0), Some(100000000))),("latencyMs", schema::integer_range(Some(0), Some(600000))),("loss", schema::number_range(Some(0.0), Some(1.0))),("operation", schema::constant_string("apply")),("profile", schema::enumeration(&values::<NetworkConditionProfile>())),("trafficId", schema::string()),("upKbps", schema::integer_range(Some(0), Some(100000000)))], &["operation","trafficId","profile"]),schema::object(&[("operation", schema::constant_string("clear")),("trafficId", schema::string())], &["operation","trafficId"]),schema::object(&[("operation", schema::constant_string("reconcile")),("trafficId", schema::string())], &["operation","trafficId"])]),
        annotations: support::mutating_annotations("Set Network condition", false, true),
        output_schema: Some(schema::root_object(&[("appConnectivityOnly", schema::boolean()),("condition", condition_schema()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("trafficId", schema::string())], &["trafficId","condition","generation","metadata"])),
        meta: None,
    }
}

pub(crate) fn export_network_flows() -> Tool {
    Tool {
        name: "export_network_flows".into(),
        title: "Export Network flows".into(),
        description: "Reads the retained request or response body of one flow (inline as text or base64 up to 128 KB, or written to an absolute path), or writes the traffic as a HAR file to an absolute path.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("direction", schema::enumeration(&values::<NetworkBodyDirection>())),("flowId", schema::string()),("operation", schema::constant_string("body")),("overwrite", schema::boolean()),("path", schema::described_string(concat!("Absolute destination path on ", this_host!(), "."))),("raw", schema::described_boolean("Keep the bytes as captured instead of decoding gzip, deflate or br.")),("trafficId", schema::string())], &["operation","trafficId","flowId"]),schema::object(&[("operation", schema::constant_string("har")),("overwrite", schema::boolean()),("path", schema::described_string(concat!("Absolute destination path on ", this_host!(), "."))),("trafficId", schema::string())], &["operation","trafficId","path"])]),
        annotations: support::mutating_annotations("Export Network flows", false, true),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("base64", schema::string()),("decodedEncodings", schema::bounded_array(schema::string(), 8)),("direction", schema::enumeration(&values::<NetworkBodyDirection>())),("flowId", schema::string()),("path", schema::string()),("reference", schema::object(&[("byteCount", schema::integer_range(Some(0), None)),("capturedCount", schema::integer_range(Some(0), None)),("charset", schema::string()),("contentEncoding", schema::string()),("filename", schema::string()),("mediaType", schema::string()),("sha256", schema::string()),("truncated", schema::boolean())], &["sha256","byteCount","capturedCount","truncated"])),("text", schema::string()),("trafficId", schema::string()),("undecodedEncoding", schema::string())], &["trafficId","flowId","direction","reference","decodedEncodings"]),schema::object(&[("byteCount", schema::integer_range(Some(0), None)),("path", schema::string()),("trafficId", schema::string())], &["trafficId","path","byteCount"])])),
        meta: None,
    }
}

fn condition_schema() -> Value {
    schema::object(
        &[
            ("downKbps", schema::integer_range(Some(0), None)),
            ("latencyMs", schema::integer_range(Some(0), None)),
            ("loss", schema::number_range(Some(0.0), Some(1.0))),
            ("offline", schema::boolean()),
            ("profile", schema::enumeration(&values::<NetworkConditionProfile>())),
            ("upKbps", schema::integer_range(Some(0), None)),
        ],
        &["profile", "downKbps", "upKbps", "latencyMs", "loss", "offline"],
    )
}

static LOG: Logger = Logger::new(Area::Mcp, "network-data");

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("get_network_condition", ToolSplit::of(&["status"]), run_condition);
    handlers.split("set_network_condition", ToolSplit::of(&["apply", "clear", "reconcile"]), run_condition);
    handlers.tool("export_network_flows", export);
}

/// A larger body goes to a file: this is what an answer carries in its text.
const MAXIMUM_INLINE_BODY_BYTES: usize = 128 * 1_024;

#[derive(Clone, Copy)]
enum ConditionOperation {
    Status,
    Apply,
    Clear,
    Reconcile,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ConditionArguments {
    traffic_id: String,
    profile: Option<NetworkConditionProfile>,
    down_kbps: Option<i64>,
    up_kbps: Option<i64>,
    latency_ms: Option<i64>,
    loss: Option<f64>,
}

async fn run_condition(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("status", ConditionOperation::Status, &["trafficId"]),
            ("apply", ConditionOperation::Apply, &["trafficId", "profile", "downKbps", "upKbps", "latencyMs", "loss"]),
            ("clear", ConditionOperation::Clear, &["trafficId"]),
            ("reconcile", ConditionOperation::Reconcile, &["trafficId"]),
        ],
        "Network condition operation must be one of: status, apply, clear, reconcile.",
    )?;
    let arguments: ConditionArguments = decode(arguments, &keys)?;
    let traffic = &arguments.traffic_id;
    let state = match operation {
        ConditionOperation::Status => context.client.network_condition_state(traffic).await?,
        ConditionOperation::Apply => context.client.apply_network_condition(traffic, &condition(&arguments)?).await?,
        ConditionOperation::Clear => context.client.clear_network_condition(traffic).await?,
        ConditionOperation::Reconcile => context.client.reconcile_network_condition(traffic).await?,
    };
    let profile = state.condition.profile.as_str();
    if state.app_connectivity_only == Some(true) {
        return answer(&format!("App connectivity is {profile}. The allowed local port is unaffected."), &state);
    }
    answer(&format!("Network condition is {profile}."), &state)
}

fn condition(arguments: &ConditionArguments) -> Result<NetworkCondition, ToolFailure> {
    let Some(profile) = arguments.profile else {
        return refuse("Network condition apply requires profile.");
    };
    let ConditionArguments { down_kbps, up_kbps, latency_ms, loss, .. } = arguments;
    if profile != NetworkConditionProfile::Custom {
        if down_kbps.is_some() || up_kbps.is_some() || latency_ms.is_some() || loss.is_some() {
            return refuse("Only the custom profile takes downKbps, upKbps, latencyMs, or loss.");
        }
        return Ok(NetworkCondition::preset(profile)?);
    }
    Ok(NetworkCondition::new(
        profile,
        down_kbps.unwrap_or(0),
        up_kbps.unwrap_or(0),
        latency_ms.unwrap_or(0),
        loss.unwrap_or(0.0),
        false,
    )?)
}

#[derive(Clone, Copy)]
enum ExportOperation {
    Body,
    Har,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ExportArguments {
    traffic_id: String,
    flow_id: Option<String>,
    direction: Option<NetworkBodyDirection>,
    path: Option<String>,
    overwrite: Option<bool>,
    raw: Option<bool>,
}

async fn export(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("body", ExportOperation::Body, &["trafficId", "flowId", "direction", "path", "overwrite", "raw"]),
            ("har", ExportOperation::Har, &["trafficId", "path", "overwrite"]),
        ],
        "Network export operation must be one of: body, har.",
    )?;
    let arguments: ExportArguments = decode(arguments, &keys)?;
    let destination = match &arguments.path {
        None => None,
        Some(path) => match absolute_path(path) {
            Some(path) => Some(path),
            None => return refuse("Network export path must be absolute."),
        },
    };
    let overwrite = arguments.overwrite.unwrap_or(false);
    match operation {
        ExportOperation::Body => {
            let Some(flow) = &arguments.flow_id else {
                return refuse("Network body requires flowId.");
            };
            let direction = arguments.direction.unwrap_or(NetworkBodyDirection::Response);
            let result = context.client.read_network_flow_body(&arguments.traffic_id, flow, direction).await?;
            let export = BodyExport { flow, direction, destination, overwrite, raw: arguments.raw.unwrap_or(false) };
            export.answer(result).await
        }
        ExportOperation::Har => {
            let Some(destination) = destination else {
                return refuse("Network har requires path.");
            };
            let result = context.client.export_network_har(&arguments.traffic_id).await?;
            write(&result.data, &destination, overwrite).await?;
            let bytes = result.data.len();
            let path = destination.display().to_string();
            answer(
                &format!("Wrote the HAR ({bytes} bytes) to {path}."),
                &json!({ "trafficId": arguments.traffic_id, "path": path, "byteCount": bytes }),
            )
        }
    }
}

struct BodyExport<'a> {
    flow: &'a str,
    direction: NetworkBodyDirection,
    destination: Option<PathBuf>,
    overwrite: bool,
    raw: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct BodyOutput<'a> {
    traffic_id: &'a str,
    flow_id: &'a str,
    direction: NetworkBodyDirection,
    reference: &'a NetworkBodyReference,
    #[serde(skip_serializing_if = "Option::is_none")]
    text: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    base64: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<String>,
    decoded_encodings: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    undecoded_encoding: Option<String>,
}

impl BodyExport<'_> {
    async fn answer(self, result: NetworkBodyReadResult) -> ToolAnswer {
        let (data, decoded_encodings, undecoded_encoding) = if self.raw {
            (result.data, Vec::new(), None)
        } else {
            let body = NetworkBodyDecoder::decode(&result.data, result.reference.content_encoding.as_deref());
            (body.data, body.decoded_encodings, body.undecoded_encoding)
        };
        let mut output = BodyOutput {
            traffic_id: &result.traffic_id,
            flow_id: self.flow,
            direction: self.direction,
            reference: &result.reference,
            text: None,
            base64: None,
            path: None,
            decoded_encodings,
            undecoded_encoding,
        };
        let bytes = data.len();
        let direction = self.direction.as_str();
        if let Some(destination) = &self.destination {
            write(&data, destination, self.overwrite).await?;
            let path = destination.display().to_string();
            let text = format!("Wrote the {direction} body ({bytes} bytes) to {path}.");
            output.path = Some(path);
            return answer(&text, &output);
        }
        if bytes > MAXIMUM_INLINE_BODY_BYTES {
            return refuse(format!(
                "The body has {bytes} bytes, more than the 128 KB returned inline; pass path to write it to a file."
            ));
        }
        match std::str::from_utf8(&data) {
            Ok(text) => output.text = Some(text),
            Err(_) => output.base64 = Some(STANDARD.encode(&data)),
        }
        answer(&format!("Read the {direction} body ({bytes} bytes)."), &output)
    }
}

/// Writes the whole file or none of it, and never over another one unless `overwrite` says so.
async fn write(data: &[u8], file: &Path, overwrite: bool) -> Result<(), ToolFailure> {
    let written = if overwrite { replace(data, file).await } else { create(data, file).await };
    written.map_err(|error| {
        LOG.debug("A network export could not be written.", &[("error", LogValue::private(&error))]);
        let message = if overwrite {
            "Trail could not write the file."
        } else {
            "Trail could not write the file; it may exist (pass overwrite)."
        };
        TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
            .detail("path", file.display().to_string())
            .into()
    })
}

async fn create(data: &[u8], file: &Path) -> std::io::Result<()> {
    let mut created = tokio::fs::OpenOptions::new().write(true).create_new(true).open(file).await?;
    created.write_all(data).await?;
    created.flush().await
}

async fn replace(data: &[u8], file: &Path) -> std::io::Result<()> {
    let name = file.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let partial = file.with_file_name(format!(".{name}.{}", uuid::Uuid::new_v4()));
    let renamed = match create(data, &partial).await {
        Ok(()) => tokio::fs::rename(&partial, file).await,
        Err(error) => Err(error),
    };
    if renamed.is_err()
        && let Err(error) = tokio::fs::remove_file(&partial).await
    {
        LOG.debug("A partial network export stayed behind.", &[("error", LogValue::private(&error))]);
    }
    renamed
}
