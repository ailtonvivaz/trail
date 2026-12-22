//! The device's clipboard text.

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::basics::{invalid_output, is_canonical_identifier, wire_metadata};
use crate::{ResponseMetadata, TrailClientError, TrailClientErrorCode, TrailErrorDetail};

pub struct ClipboardContract;

impl ClipboardContract {
    pub const MAXIMUM_UTF8_BYTES: usize = 4 * 1_024 * 1_024;

    pub fn validate(text: &str) -> Result<(), TrailClientError> {
        let byte_count = text.len();
        if byte_count > Self::MAXIMUM_UTF8_BYTES {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Clipboard text exceeds the 4 MiB UTF-8 limit.",
            )
            .with_details(vec![
                TrailErrorDetail::new("maximumBytes", Self::MAXIMUM_UTF8_BYTES.to_string()),
                TrailErrorDetail::new("actualBytes", byte_count.to_string()),
            ]));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ClipboardReadResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub text: String,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ClipboardWriteResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "byteCount")]
    pub byte_count: i64,
    pub metadata: ResponseMetadata,
}

/// The generation of an answer about a device and its Session.
fn response_generation(device_id: &str, session_id: &str, generation: i64) -> Option<u64> {
    u64::try_from(generation).ok().filter(|generation| {
        *generation > 0 && is_canonical_identifier(device_id) && is_canonical_identifier(session_id)
    })
}

impl TryFrom<api::ClipboardReadResponse> for ClipboardReadResult {
    type Error = TrailClientError;

    fn try_from(source: api::ClipboardReadResponse) -> Result<Self, Self::Error> {
        let generation =
            response_generation(&source.device_id, &source.session_id, source.generation)
                .filter(|_| source.text.len() <= ClipboardContract::MAXIMUM_UTF8_BYTES)
                .ok_or_else(|| invalid_output("clipboardRead"))?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            text: source.text,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::ClipboardWriteResponse> for ClipboardWriteResult {
    type Error = TrailClientError;

    fn try_from(source: api::ClipboardWriteResponse) -> Result<Self, Self::Error> {
        let generation =
            response_generation(&source.device_id, &source.session_id, source.generation)
                .filter(|_| {
                    usize::try_from(source.byte_count)
                        .is_ok_and(|count| count <= ClipboardContract::MAXIMUM_UTF8_BYTES)
                })
                .ok_or_else(|| invalid_output("clipboardWrite"))?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            byte_count: source.byte_count,
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn text_over_four_mebibytes_is_refused_with_both_sizes() {
        assert_eq!(ClipboardContract::validate("Ada"), Ok(()));
        let text = "a".repeat(ClipboardContract::MAXIMUM_UTF8_BYTES + 1);
        let error = ClipboardContract::validate(&text).expect_err("too large");
        assert_eq!(error.code, TrailClientErrorCode::InvalidArgument);
        assert_eq!(error.detail("maximumBytes"), Some("4194304"));
        assert_eq!(error.detail("actualBytes"), Some("4194305"));
    }

    #[test]
    fn a_read_keeps_its_keys_and_a_zero_generation_is_refused() {
        let response = |generation: i64| -> api::ClipboardReadResponse {
            serde_json::from_value(json!({
                "deviceId": "android:TESTSERIAL01", "sessionId": "s", "generation": generation,
                "text": "Ada",
                "metadata": {"protocolVersion": {"major": 0, "minor": 1}, "correlationId": "c"},
            }))
            .expect("clipboard response")
        };
        let result = ClipboardReadResult::try_from(response(2)).expect("valid read");
        assert_eq!(
            serde_json::to_value(result).expect("json"),
            json!({
                "deviceID": "android:TESTSERIAL01", "sessionID": "s", "generation": 2,
                "text": "Ada",
                "metadata": {"protocolVersion": {"major": 0, "minor": 1}, "correlationId": "c"},
            })
        );
        assert_eq!(
            ClipboardReadResult::try_from(response(0)),
            Err(invalid_output("clipboardRead"))
        );
    }
}
