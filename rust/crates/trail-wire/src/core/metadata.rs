//! The metadata every response carries.

use trail_api as api;

pub fn protocol_version(source: api::ProtocolVersion) -> api::ProtocolVersion {
    source
}

pub fn metadata(correlation_id: &str, version: api::ProtocolVersion) -> api::ResponseMetadata {
    api::ResponseMetadata {
        protocol_version: protocol_version(version),
        correlation_id: correlation_id.to_owned(),
    }
}
