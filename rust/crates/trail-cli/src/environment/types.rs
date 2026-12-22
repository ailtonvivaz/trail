//! The values of the command environment that no other crate defines.

use futures_util::stream::BoxStream;
use serde::Serialize;
use trail_client::installation::TrailProductVersion;
use trail_client::stream::{ScreenStreamEvent, ScreenStreamOpened};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    LogFollowEvent, LogFollowOpened, NetworkEventStreamEvent, NetworkEventStreamOpened, SessionHoldEvent,
    SessionSnapshot,
};

/// What a stream of the environment yields.
pub type Events<T> = BoxStream<'static, TrailClientResult<T>>;

pub(crate) fn unconfigured(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Internal, message)
}

pub(crate) fn unobserved<T: Send + 'static>() -> Events<T> {
    let failure = Err(unconfigured("No observation operation was configured."));
    Box::pin(futures_util::stream::once(async move { failure }))
}

/// Ends what a stream holds on the daemon. Calling it again changes nothing.
#[async_trait::async_trait]
pub trait StreamClose: Send + Sync {
    async fn close(&self) -> TrailClientResult<()>;
}

/// A device held for as long as this process keeps it.
pub struct CommandSessionHold {
    pub acquired_session: SessionSnapshot,
    pub events: Events<SessionHoldEvent>,
    pub releaser: Box<dyn StreamClose>,
}

pub struct CommandScreenStream {
    pub opened: ScreenStreamOpened,
    pub events: Events<ScreenStreamEvent>,
    pub closer: Box<dyn StreamClose>,
}

pub struct CommandLogFollow {
    pub opened: LogFollowOpened,
    pub events: Events<LogFollowEvent>,
    pub closer: Box<dyn StreamClose>,
}

pub struct CommandNetworkEventStream {
    pub opened: NetworkEventStreamOpened,
    pub events: Events<NetworkEventStreamEvent>,
    pub closer: Box<dyn StreamClose>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum NetworkBodyDirection {
    Request,
    Response,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum MicrophoneDriverAction {
    Install,
    Remove,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RemoteAccessAction {
    Status,
    Enable,
    Disable,
    /// Opens a pairing window for a link: the device that uses it still waits for the code and the
    /// person's approval.
    Pair,
    /// Lifts the pause three refused or expired nearby requests started.
    ResumeNearby,
    Allow {
        request_id: String,
        code: Option<String>,
    },
    Refuse {
        request_id: String,
    },
    Revoke {
        client_id: String,
    },
}

/// The archive `diagnostics export` wrote.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DiagnosticsExport {
    pub path: String,
    pub size_bytes: i64,
    pub sections: Vec<DiagnosticsSection>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DiagnosticsSection {
    pub name: String,
    pub status: DiagnosticsSectionStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum DiagnosticsSectionStatus {
    Collected,
    Skipped,
    Failed,
}

/// What the newest release of the update feed is against the installed version.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateStatus {
    pub installed: TrailProductVersion,
    pub latest: TrailProductVersion,
    pub is_update_available: bool,
    #[serde(rename = "downloadURL")]
    pub download_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minimum_system_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub length: Option<i64>,
    pub requires_newer_system: bool,
}
