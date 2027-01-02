//! Host boundary of the Trail daemon and its clients.
//!
//! Every behavior that depends on the operating system lives here, behind one API: where data
//! goes, how protected state files are written and read, how a process proves who it is, the
//! interprocess locks, folder events, termination signals and child processes. The rest of the
//! workspace never uses `cfg(unix)`/`cfg(windows)` for these concerns, so porting to a new host
//! means porting this crate.

#![forbid(unsafe_code)]

mod daemon_infrastructure_error;
mod daemon_interprocess_lock;
mod daemon_process_detachment;
mod daemon_process_identity;
mod daemon_secure_file;
pub mod directory_watch;
mod file_identity;
mod file_replacement;
mod host_facts;
pub mod identity;
pub mod lock;
pub mod network_interfaces;
mod own_ports;
pub mod paths;
pub mod process;
pub mod secure_fs;
pub mod shutdown;
pub mod token;
pub mod user_files;
#[cfg(windows)]
mod windows_files;

pub use daemon_infrastructure_error::*;
pub use daemon_interprocess_lock::*;
pub use daemon_process_detachment::*;
pub use daemon_process_identity::*;
pub use daemon_secure_file::*;
pub use directory_watch::{DirectoryWatch, DirectoryWatchEvent};
pub use file_identity::{FileIdentity, file_identity, open_file_identity};
pub use file_replacement::replace_file;
pub use host_facts::{
    computer_name, daemon_transport_available, has_gpu, local_host_name, operating_system_version_string,
};
pub use network_interfaces::{InterfaceIpv4Address, interface_index, interface_ipv4_addresses};
pub use own_ports::{GrantedPort, OwnPort};
pub use shutdown::{TerminationSignal, TerminationSignals};

/// Error of a host operation, with the operation and path it concerned.
#[derive(Debug, thiserror::Error)]
pub enum HostError {
    #[error("{operation} failed for {path}: {source}")]
    Io {
        operation: &'static str,
        path: std::path::PathBuf,
        #[source]
        source: std::io::Error,
    },
    #[error("{0}")]
    Unsafe(String),
    #[error("{0} is not supported on this host")]
    Unsupported(&'static str),
}

impl HostError {
    pub(crate) fn io(operation: &'static str, path: impl Into<std::path::PathBuf>, source: std::io::Error) -> Self {
        Self::Io { operation, path: path.into(), source }
    }
}

pub type Result<T> = std::result::Result<T, HostError>;
