//! What the daemon's services hand to whoever serves them.

use std::sync::Arc;

use futures_util::future::BoxFuture;
use trail_base::DeviceId;
use trail_diagnostics::{LogFollowProviderSubscription, LogFollowRequest};
use trail_runtime::SessionSnapshot;
use trail_session::SessionHandle;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SessionHoldReleaseReason {
    ClientRequest,
    Disconnected,
    Cancelled,
    DaemonShutdown,
    Invalidated,
}

impl SessionHoldReleaseReason {
    pub const ALL: [Self; 5] =
        [Self::ClientRequest, Self::Disconnected, Self::Cancelled, Self::DaemonShutdown, Self::Invalidated];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ClientRequest => "clientRequest",
            Self::Disconnected => "disconnected",
            Self::Cancelled => "cancelled",
            Self::DaemonShutdown => "daemonShutdown",
            Self::Invalidated => "invalidated",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SessionHoldRelease {
    pub connection_id: String,
    pub device_id: DeviceId,
    pub session_id: String,
    pub reason: SessionHoldReleaseReason,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScreenStreamRelease {
    pub connection_id: String,
    pub stream_id: String,
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub reason: SessionHoldReleaseReason,
}

/// Told the connection whose lease just ended.
pub type CloseObserver = Arc<dyn Fn(String) -> BoxFuture<'static, ()> + Send + Sync>;

/// A Session just opened for one connection.
#[derive(Debug)]
pub struct OpenedSession {
    pub handle: SessionHandle,
    pub snapshot: SessionSnapshot,
}

/// A Session opened to follow a device's logs, with the producer that follows them.
pub struct OpenedLogFollow {
    pub session: OpenedSession,
    pub request: LogFollowRequest,
    pub subscription: LogFollowProviderSubscription,
}
