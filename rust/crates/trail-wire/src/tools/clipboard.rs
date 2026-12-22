//! Clipboard reads and writes.

use trail_api as api;
use trail_base::TrailResult;
use trail_tools::{ClipboardReadResult, ClipboardWriteResult};

use crate::core::{exact_int, metadata};

pub fn clipboard_read(
    source: &ClipboardReadResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ClipboardReadResponse> {
    Ok(api::ClipboardReadResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        text: source.text.clone(),
        metadata: metadata(correlation_id, version),
    })
}

pub fn clipboard_write(
    source: &ClipboardWriteResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ClipboardWriteResponse> {
    Ok(api::ClipboardWriteResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        byte_count: exact_int(source.byte_count as u64, "byteCount")?,
        metadata: metadata(correlation_id, version),
    })
}
