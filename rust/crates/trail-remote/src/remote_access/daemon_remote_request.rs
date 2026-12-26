//! Set for the duration of a request that came through the remote listener: which paired client
//! sent it, or none (a device that is pairing has no certificate yet). Unset on the loopback
//! listener. The remote request policy decides what a remote request may do; handlers check it
//! too.

use std::future::Future;

use crate::remote_access::remote_client_store::RemoteClientRecord;

/// Who sent a request through the remote listener.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonRemoteRequestCaller {
    pub client: Option<RemoteClientRecord>,
    pub source_address: Option<String>,
}

tokio::task_local! {
    static CALLER: Option<DaemonRemoteRequestCaller>;
}

/// The request being served and who sent it.
#[derive(Debug, Clone, Copy)]
pub struct DaemonRemoteRequest;

impl DaemonRemoteRequest {
    /// The caller of the request this task serves; `None` on the loopback listener.
    pub fn caller() -> Option<DaemonRemoteRequestCaller> {
        CALLER.try_with(Clone::clone).ok().flatten()
    }

    /// Runs `body` as the request of `caller`. The caller does not cross into tasks `body` spawns.
    pub async fn with_caller<F: Future>(caller: Option<DaemonRemoteRequestCaller>, body: F) -> F::Output {
        CALLER.scope(caller, body).await
    }
}
