//! The transport of a log follow and how its failures read.

use crate::channel::{ChannelFailure, SystemChannelSocketFactory};
use crate::{TrailClientError, TrailClientErrorCode};

pub(super) fn system_factory() -> SystemChannelSocketFactory {
    SystemChannelSocketFactory::new("/v0/log-follows", failure)
}

fn failure(failure: ChannelFailure) -> TrailClientError {
    use TrailClientErrorCode as Code;
    match failure {
        ChannelFailure::Closed => TrailClientError::new(Code::Cancelled, "The log follow was cancelled."),
        ChannelFailure::Handshake(401) => {
            TrailClientError::new(Code::Unauthenticated, "The daemon rejected the current credential.")
        }
        ChannelFailure::Handshake(403) => {
            TrailClientError::new(Code::Forbidden, "The daemon refused the log follow connection.")
        }
        ChannelFailure::Handshake(400..=499) => {
            TrailClientError::new(Code::ProtocolMismatch, "The daemon rejected the log follow handshake.")
        }
        ChannelFailure::Handshake(500..=599) => TrailClientError::new(
            Code::DaemonUnavailable,
            "The daemon could not accept the log follow connection.",
        )
        .retryable(true),
        ChannelFailure::Handshake(_) | ChannelFailure::Transport => {
            TrailClientError::new(Code::DaemonUnavailable, "The log follow transport failed.").retryable(true)
        }
    }
}
