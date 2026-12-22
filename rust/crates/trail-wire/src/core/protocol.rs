//! The protocol version a request names and the one the daemon speaks.

use trail_api::ProtocolVersion;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

pub const PROTOCOL_VERSION_HEADER: &str = "X-Trail-Protocol-Version";

/// The version header of a request, checked against the one the daemon speaks.
pub fn negotiate_protocol_version(requested: Option<&str>) -> TrailResult<ProtocolVersion> {
    let Some(requested) = requested else {
        return Err(header_error("The protocol version header is required."));
    };
    let parsed: ProtocolVersion = requested
        .parse()
        .map_err(|_| header_error("The protocol version header is invalid."))?;
    if parsed != ProtocolVersion::CURRENT {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The requested protocol version is not supported.",
        )
        .detail("requested", requested)
        .detail("supported", ProtocolVersion::CURRENT.to_string()));
    }
    Ok(ProtocolVersion::CURRENT)
}

fn header_error(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
        .detail("field", PROTOCOL_VERSION_HEADER)
}
