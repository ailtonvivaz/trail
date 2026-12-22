//! Host boundary of the Trail daemon and its clients.
//!
//! Every behavior that depends on the operating system lives here, behind one API: where data
//! goes, how protected state files are written and read, how a process proves who it is, the
//! interprocess lock, shutdown signals and child processes. The rest of the workspace never uses
//! `cfg(unix)`/`cfg(windows)` for these concerns, so porting to a new host means porting this
//! crate.

pub mod identity;
pub mod lock;
pub mod paths;
pub mod process;
pub mod secure_fs;
pub mod shutdown;
pub mod token;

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
