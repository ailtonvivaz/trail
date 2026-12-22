//! The transport of a Session hold and how its failures read.

use crate::channel::{ChannelFailure, SystemChannelSocketFactory};
use crate::{TrailClientError, TrailClientErrorCode};

pub(super) fn system_factory() -> SystemChannelSocketFactory {
    SystemChannelSocketFactory::new("/v0/session-holds", failure)
}

fn failure(failure: ChannelFailure) -> TrailClientError {
    match failure {
        ChannelFailure::Closed => {
            TrailClientError::new(TrailClientErrorCode::Cancelled, "The Session hold was cancelled.")
        }
        ChannelFailure::Handshake(401) => TrailClientError::new(
            TrailClientErrorCode::Unauthenticated,
            "The daemon rejected the current credential.",
        ),
        ChannelFailure::Handshake(_) | ChannelFailure::Transport => {
            TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "The Session hold connection failed.")
                .retryable(true)
        }
    }
}
