//! Trail state an agent can read by address instead of through a tool: one device, one Capture of
//! the gallery. Read on demand from the daemon; nothing is pushed (no subscribe).

use std::sync::Arc;

use base64::Engine;
use percent_encoding::percent_decode_str;
use serde_json::{Value, json};
use trail_logging::{Area, LogValue, Logger};

use crate::client::{CaptureReference, TrailMcpClient};
use crate::protocol::RpcError;
use crate::result::{Content, ToolFailure};

static LOG: Logger = Logger::new(Area::Mcp, "server");

pub const DEVICE_PREFIX: &str = "trail://devices/";
pub const CAPTURE_PREFIX: &str = "trail://captures/";

pub fn templates() -> Value {
    json!([
        {
            "uriTemplate": format!("{DEVICE_PREFIX}{{deviceId}}"),
            "name": "trail-device",
            "title": "Trail device",
            "description": "One device as Trail sees it now: platform, name, runtime, state and whether its Session is ready.",
            "mimeType": "application/json",
            "annotations": { "audience": ["assistant"], "priority": 0.5 },
        },
        {
            "uriTemplate": format!("{CAPTURE_PREFIX}{{captureId}}"),
            "name": "trail-capture",
            "title": "Trail capture",
            "description": "One Capture of the gallery: its record and, for an image, the screen it kept.",
            "mimeType": "application/json",
            "annotations": { "audience": ["assistant", "user"], "priority": 0.5 },
        },
    ])
}

pub struct TrailMcpStateResources {
    pub client: Arc<dyn TrailMcpClient>,
}

impl TrailMcpStateResources {
    /// The contents of the resource at `uri`, or `None` when the address is not Trail state.
    pub async fn read(&self, uri: &str) -> Result<Option<Vec<Value>>, RpcError> {
        if let Some(device_id) = identifier(uri, DEVICE_PREFIX) {
            let list = self.client.devices().await.map_err(client_failure)?;
            let device = list
                .get("devices")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .find(|device| device.get("deviceId").and_then(Value::as_str) == Some(&device_id));
            let Some(device) = device else {
                return Err(RpcError::invalid_params(format!(
                    "No device {device_id}. list_devices lists the devices."
                )));
            };
            return Ok(Some(vec![text_content(uri, device)?]));
        }
        if let Some(capture_id) = identifier(uri, CAPTURE_PREFIX) {
            let result = self
                .client
                .read_capture(&CaptureReference::Id(capture_id))
                .await
                .map_err(client_failure)?;
            let capture = &result["capture"];
            let mut contents = vec![text_content(uri, capture)?];
            if let Some(file) = capture["image"]["file"].as_str()
                && let Some(package) = capture["path"].as_str()
            {
                match std::fs::read(std::path::Path::new(package).join(file)) {
                    Ok(png) => contents.push(json!({
                        "uri": uri,
                        "mimeType": "image/png",
                        "blob": base64::engine::general_purpose::STANDARD.encode(png),
                    })),
                    Err(error) => LOG.debug(
                        "Capture image not attached to its resource",
                        &[("error.type", LogValue::error_type(&error))],
                    ),
                }
            }
            return Ok(Some(contents));
        }
        Ok(None)
    }
}

fn client_failure(error: trail_client::TrailClientError) -> RpcError {
    RpcError::internal(error.to_string())
}

fn text_content(uri: &str, value: &Value) -> Result<Value, RpcError> {
    let text = serde_json::to_string_pretty(value)
        .map_err(|error| RpcError::internal(error.to_string()))?;
    Ok(json!({ "uri": uri, "mimeType": "application/json", "text": text }))
}

/// A `resource_link` to a Capture (its JSON model), so an agent can cite or reread it without
/// carrying it.
pub fn link(capture: &Value) -> Result<Content, ToolFailure> {
    let field = |name: &str| {
        capture
            .get(name)
            .and_then(Value::as_str)
            .ok_or(ToolFailure::Unexpected("Capture without its identity"))
    };
    Ok(Content::ResourceLink {
        uri: format!("{CAPTURE_PREFIX}{}", field("captureId")?),
        name: field("name")?.to_owned(),
        title: capture
            .get("title")
            .and_then(Value::as_str)
            .map(str::to_owned),
        description: Some(format!("{} Capture at {}", field("kind")?, field("path")?)),
        mime_type: Some("application/json".to_owned()),
    })
}

/// The percent-decoded identifier after `prefix`, when it is one path segment of a sane size.
pub fn identifier(uri: &str, prefix: &str) -> Option<String> {
    let raw = uri.strip_prefix(prefix)?;
    // A stray `%` is an invalid address, not a literal character.
    let bytes = raw.as_bytes();
    let well_formed = bytes.iter().enumerate().all(|(index, byte)| {
        *byte != b'%'
            || bytes
                .get(index + 1..index + 3)
                .is_some_and(|digits| digits.iter().all(u8::is_ascii_hexdigit))
    });
    if !well_formed {
        return None;
    }
    let identifier = match percent_decode_str(raw).decode_utf8() {
        Ok(identifier) => identifier,
        Err(error) => {
            LOG.debug(
                "Resource address is not text",
                &[("error", LogValue::error(&error))],
            );
            return None;
        }
    };
    (!identifier.is_empty() && !identifier.contains('/') && identifier.len() <= 1_024)
        .then(|| identifier.into_owned())
}
