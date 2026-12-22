//! What a tool call answers.

use std::collections::BTreeMap;

use base64::Engine;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use trail_client::{Surface, TrailClientError, TrailClientErrorCode};
use trail_logging::{Area, LogValue, Logger};
use unicode_segmentation::UnicodeSegmentation;

use crate::arguments::TrailMcpArgumentError;

static LOG: Logger = Logger::new(Area::Mcp, "server");

const PUBLIC_OPERATION_FAILURE_MESSAGE: &str = "Trail could not complete the tool call.";
/// The text of a successful result is a one-line summary: Claude Code never shows it to the model
/// (only `structuredContent`) and Codex reads it next to the structure, so everything the agent
/// needs lives in the structure. A longer summary is cut, never refused.
pub const MAXIMUM_SUMMARY_BYTES: usize = 512;
pub const MAXIMUM_STRUCTURED_CONTENT_BYTES: usize = 256 * 1_024;
pub const MAXIMUM_MEDIA_BYTES: usize = 8 * 1_024 * 1_024;

/// Detail keys that cross the MCP boundary: what an agent acts on, never a path, a native error, an
/// executable, a free-text cause or a value the user typed.
pub const AGENT_DETAIL_KEYS: &[&str] = &[
    "presence",
    "reason",
    "field",
    "operation",
    "capability",
    "requested",
    "supported",
    "applicationId",
    "bundleId",
    "deviceId",
    "sessionId",
    "generation",
    "snapshotId",
    "actionId",
    "elementId",
    "captureId",
    "exportId",
    "trafficId",
    "candidateCount",
    "count",
    "minimum",
    "maximum",
    "maximumBytes",
    "bytes",
    "kind",
    "status",
    "phase",
    "feature",
    "setting",
    "orientation",
    "scope",
    // application_not_foreground: the app the daemon saw in front (a bundle or package id), so the
    // message can name it. Absent when no app was observed in front.
    "foregroundApplicationId",
    // A Wi-Fi connection or pairing that failed: the stable diagnostic code, never a secret.
    "diagnostic",
    // A scroll's failure: how far it went, which way, in what, and the target's last state.
    "swipes",
    "direction",
    "containerId",
    "state",
    // A batch refused before it ran: which step (from 1), tool and variable.
    "step",
    "tool",
    "variable",
];

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type")]
pub enum Content {
    #[serde(rename = "text")]
    Text { text: String },
    #[serde(rename = "image")]
    Image {
        data: String,
        #[serde(rename = "mimeType")]
        mime_type: String,
    },
    #[serde(rename = "resource_link")]
    ResourceLink {
        uri: String,
        name: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        description: Option<String>,
        #[serde(rename = "mimeType", skip_serializing_if = "Option::is_none")]
        mime_type: Option<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CallToolResult {
    pub content: Vec<Content>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub structured_content: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_error: Option<bool>,
    #[serde(rename = "_meta", skip_serializing_if = "Option::is_none")]
    pub meta: Option<Map<String, Value>>,
}

/// A failed call as the agent reads it (never the correlation id: the log line always has it).
/// Claude Code hands the model only the text of an `isError` result, so the text is this payload as
/// one line of JSON; there is no `structuredContent` (it would not match the tool's `outputSchema`,
/// and Codex would read it twice).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrailMcpErrorPayload {
    // Declared in key order, which is the order the line is written in.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub causes: Vec<String>,
    pub code: String,
    /// The failure's details an agent can act on, only keys in [`AGENT_DETAIL_KEYS`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<BTreeMap<String, String>>,
    pub message: String,
    pub retryable: bool,
    /// What the user decided in the client before the call failed.
    #[serde(
        rename = "userDecision",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub user_decision: Option<String>,
}

impl TrailMcpErrorPayload {
    pub fn new(code: impl Into<String>, message: impl Into<String>, retryable: bool) -> Self {
        Self {
            causes: Vec::new(),
            code: code.into(),
            details: None,
            message: message.into(),
            retryable,
            user_decision: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResponseLimitKind {
    StructuredContent,
    Media,
}

impl ResponseLimitKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::StructuredContent => "structured_content",
            Self::Media => "media",
        }
    }
}

/// Why a tool call failed.
#[derive(Debug, Clone, PartialEq)]
pub enum ToolFailure {
    Arguments(TrailMcpArgumentError),
    Client(TrailClientError),
    ResponseLimit {
        kind: ResponseLimitKind,
        actual_bytes: usize,
        maximum_bytes: usize,
    },
    Cancelled,
    /// Anything else, named by its type for the log; its text never leaves the process.
    Unexpected(&'static str),
}

impl From<TrailMcpArgumentError> for ToolFailure {
    fn from(error: TrailMcpArgumentError) -> Self {
        Self::Arguments(error)
    }
}

impl From<TrailClientError> for ToolFailure {
    fn from(error: TrailClientError) -> Self {
        Self::Client(error)
    }
}

pub fn success(
    text: &str,
    output: Value,
    additional_content: Vec<Content>,
) -> Result<CallToolResult, ToolFailure> {
    let structured_bytes = output.to_string().len();
    if structured_bytes > MAXIMUM_STRUCTURED_CONTENT_BYTES {
        return Err(ToolFailure::ResponseLimit {
            kind: ResponseLimitKind::StructuredContent,
            actual_bytes: structured_bytes,
            maximum_bytes: MAXIMUM_STRUCTURED_CONTENT_BYTES,
        });
    }
    let mut content = vec![Content::Text {
        text: summary_line(text),
    }];
    content.extend(additional_content);
    Ok(CallToolResult {
        content,
        structured_content: Some(output),
        is_error: Some(false),
        meta: None,
    })
}

pub fn image(
    text: &str,
    data: &[u8],
    mime_type: &str,
    output: Value,
    additional_content: Vec<Content>,
) -> Result<CallToolResult, ToolFailure> {
    if data.len() > MAXIMUM_MEDIA_BYTES {
        return Err(ToolFailure::ResponseLimit {
            kind: ResponseLimitKind::Media,
            actual_bytes: data.len(),
            maximum_bytes: MAXIMUM_MEDIA_BYTES,
        });
    }
    let mut content = vec![Content::Image {
        data: base64::engine::general_purpose::STANDARD.encode(data),
        mime_type: mime_type.to_owned(),
    }];
    content.extend(additional_content);
    success(text, output, content)
}

pub fn failure(error: &ToolFailure, tool_name: &str) -> CallToolResult {
    let tool = ("tool", LogValue::private(tool_name));
    let payload = match error {
        ToolFailure::ResponseLimit {
            kind,
            actual_bytes,
            maximum_bytes,
        } => {
            LOG.debug(
                "Trail MCP response exceeded its protocol budget",
                &[
                    tool,
                    ("kind", LogValue::private(kind.as_str())),
                    ("actual.bytes", LogValue::public(*actual_bytes)),
                    ("maximum.bytes", LogValue::public(*maximum_bytes)),
                ],
            );
            TrailMcpErrorPayload::new(
                "response_too_large",
                "Trail produced more evidence than this MCP response allows. Narrow or page the request.",
                true,
            )
        }
        ToolFailure::Client(error) => {
            LOG.debug(
                "Trail client operation failed",
                &[
                    tool,
                    ("error.code", LogValue::public(error.code.as_str())),
                    ("cid", LogValue::id(&error.correlation_id)),
                ],
            );
            let mut payload = TrailMcpErrorPayload::new(
                error.code.as_str(),
                agent_guidance(error)
                    .unwrap_or_else(|| PUBLIC_OPERATION_FAILURE_MESSAGE.to_owned()),
                error.retryable,
            );
            payload.causes = error
                .causes
                .iter()
                .map(|code| code.as_str().to_owned())
                .collect();
            payload.details = agent_details(error);
            payload
        }
        ToolFailure::Arguments(error) => {
            LOG.debug("Trail MCP rejected tool arguments", &[tool]);
            TrailMcpErrorPayload::new(
                TrailClientErrorCode::InvalidArgument.as_str(),
                error.message.clone(),
                false,
            )
        }
        ToolFailure::Cancelled => {
            LOG.debug("Trail MCP tool call was cancelled", &[tool]);
            TrailMcpErrorPayload::new(
                TrailClientErrorCode::Cancelled.as_str(),
                "Trail tool call was cancelled.",
                false,
            )
        }
        ToolFailure::Unexpected(error_type) => {
            LOG.debug(
                "Unexpected Trail MCP tool failure",
                &[tool, ("error.type", LogValue::public(*error_type))],
            );
            TrailMcpErrorPayload::new(
                TrailClientErrorCode::Internal.as_str(),
                PUBLIC_OPERATION_FAILURE_MESSAGE,
                false,
            )
        }
    };
    error_result(&payload)
}

/// Trail-owned guidance for a failure an agent can act on. The table is shared with the CLI; the
/// daemon's own message never crosses the MCP boundary.
pub fn agent_guidance(error: &TrailClientError) -> Option<String> {
    error.guidance(&Surface::MCP)
}

pub fn agent_details(error: &TrailClientError) -> Option<BTreeMap<String, String>> {
    let mut allowed: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
    for detail in &error.details {
        if !AGENT_DETAIL_KEYS.contains(&detail.key.as_str()) {
            continue;
        }
        if detail.key == "exportId" && !is_uuid(&detail.value) {
            continue;
        }
        let values = allowed.entry(&detail.key).or_default();
        if !values.contains(&detail.value.as_str()) {
            values.push(&detail.value);
        }
    }
    (!allowed.is_empty()).then(|| {
        allowed
            .into_iter()
            .map(|(key, values)| (key.to_owned(), values.join(", ")))
            .collect()
    })
}

/// The 8-4-4-4-12 hexadecimal form of a UUID.
fn is_uuid(text: &str) -> bool {
    text.len() == 36
        && text.bytes().enumerate().all(|(index, byte)| match index {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        })
}

/// The summary as one line within [`MAXIMUM_SUMMARY_BYTES`].
pub fn summary_line(text: &str) -> String {
    let line = text
        .split([
            '\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}',
        ])
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    if line.len() <= MAXIMUM_SUMMARY_BYTES {
        return line;
    }
    let mut cut = String::new();
    for character in line.graphemes(true) {
        if cut.len() + character.len() + 3 > MAXIMUM_SUMMARY_BYTES {
            break;
        }
        cut.push_str(character);
    }
    cut + "…"
}

pub fn error_result(payload: &TrailMcpErrorPayload) -> CallToolResult {
    CallToolResult {
        content: vec![Content::Text {
            text: error_text(payload),
        }],
        structured_content: None,
        is_error: Some(true),
        meta: None,
    }
}

pub fn error_text(payload: &TrailMcpErrorPayload) -> String {
    match serde_json::to_string(payload) {
        Ok(text) => text,
        Err(error) => {
            LOG.debug(
                "Could not encode a tool failure",
                &[("error", LogValue::error(&error))],
            );
            r#"{"code":"internal","message":"Trail could not complete the tool call.","retryable":false}"#.to_owned()
        }
    }
}

/// The same failure with what the user decided, read back from the result's JSON text.
pub fn noting_user_decision(note: &str, result: CallToolResult) -> CallToolResult {
    let Some(Content::Text { text }) = result.content.first() else {
        return result;
    };
    match serde_json::from_str::<TrailMcpErrorPayload>(text) {
        Ok(mut payload) => {
            payload.user_decision = Some(note.to_owned());
            error_result(&payload)
        }
        Err(error) => {
            LOG.debug(
                "Result text is not a Trail failure",
                &[("error", LogValue::error(&error))],
            );
            result
        }
    }
}
