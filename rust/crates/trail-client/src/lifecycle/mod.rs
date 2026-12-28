//! Finding, checking, starting and replacing the daemon.

mod daemon_lifecycle;
mod dependencies;
mod published_daemon;
mod registry;
mod startup_lock;

use serde::Serialize;
use serde::ser::{SerializeMap, Serializer};
use trail_api::ProtocolVersion;

pub(crate) use daemon_lifecycle::public_identity;
pub use daemon_lifecycle::{CLIENT_BUILD_REPLACED_REASON, DaemonLifecycle, TrailClientDaemonLifecycle};
pub use dependencies::{
    DaemonHealthChecking, DaemonProcessLaunching, DaemonReplacing, ProcessIdentityReading, SystemDaemonHealthChecker,
    SystemDaemonProcessLauncher, SystemDaemonReplacer, SystemProcessIdentityReader,
};
pub use registry::{DaemonRegistry, DaemonStateStore, LoadedDaemonState};
pub use startup_lock::StartupLock;

use crate::installation::TrailProductVersion;

/// The public identity of a running daemon.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct RunningDaemon {
    #[serde(rename = "daemonBootId")]
    pub daemon_boot_id: String,
    #[serde(rename = "pid")]
    pub process_id: i32,
    #[serde(rename = "baseURL")]
    pub base_url: String,
    #[serde(rename = "protocolVersion")]
    pub protocol_version: ProtocolVersion,
    #[serde(rename = "productVersion", skip_serializing_if = "Option::is_none")]
    pub product_version: Option<TrailProductVersion>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub executable: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DaemonStatus {
    Stopped,
    Running(RunningDaemon),
    Indeterminate(String),
}

impl Serialize for DaemonStatus {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        struct Value<T> {
            #[serde(rename = "_0")]
            value: T,
        }
        let mut map = serializer.serialize_map(Some(1))?;
        match self {
            Self::Stopped => map.serialize_entry("stopped", &std::collections::BTreeMap::<String, ()>::new())?,
            Self::Running(daemon) => map.serialize_entry("running", &Value { value: daemon })?,
            Self::Indeterminate(reason) => map.serialize_entry("indeterminate", &Value { value: reason })?,
        }
        map.end()
    }
}
