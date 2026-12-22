//! The transport of Network live events and how its failures read.

use crate::channel::{ChannelFailure, SystemChannelSocketFactory};
use crate::{TrailClientError, TrailClientErrorCode};

pub(super) fn system_factory() -> SystemChannelSocketFactory {
    SystemChannelSocketFactory::new("/v0/network-events", failure)
}

fn failure(failure: ChannelFailure) -> TrailClientError {
    use TrailClientErrorCode as Code;
    match failure {
        ChannelFailure::Closed => {
            TrailClientError::new(Code::Cancelled, "The Network live event connection was cancelled.")
        }
        ChannelFailure::Handshake(401) => TrailClientError::new(
            Code::Unauthenticated,
            "The daemon rejected the Network live event credential.",
        ),
        ChannelFailure::Handshake(403) => {
            TrailClientError::new(Code::Forbidden, "The daemon refused the Network live event connection.")
        }
        ChannelFailure::Handshake(400..=499) => TrailClientError::new(
            Code::ProtocolMismatch,
            "The daemon rejected the Network live event handshake.",
        ),
        ChannelFailure::Handshake(500..=599) => TrailClientError::new(
            Code::DaemonUnavailable,
            "The daemon could not accept the Network live event connection.",
        )
        .retryable(true),
        ChannelFailure::Handshake(_) | ChannelFailure::Transport => {
            TrailClientError::new(Code::DaemonUnavailable, "The Network live event connection failed.")
                .retryable(true)
        }
    }
}
