//! What a network event stream connection sends, and which protocol it speaks.

use trail_api::ProtocolVersion;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

/// One text message for the connection's writer; `terminal` ends the connection after it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonNetworkEventWireResponse {
    pub text: String,
    pub terminal: bool,
}

pub struct DaemonNetworkEventWireProtocol;

impl DaemonNetworkEventWireProtocol {
    pub fn validate(version: ProtocolVersion) -> TrailResult<()> {
        if version != ProtocolVersion::CURRENT {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "Network event streams speak another Trail protocol.",
            ));
        }
        Ok(())
    }
}
