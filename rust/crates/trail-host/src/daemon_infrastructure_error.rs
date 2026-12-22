//! The failures of the daemon's own state on disk: its folder, files, locks and process identity.

/// A failure of the daemon's state on disk, with the reason or the operation and path it concerned.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum DaemonInfrastructureError {
    #[error("Invalid daemon state: {0}")]
    InvalidState(String),
    #[error("Invalid daemon registry: {0}")]
    InvalidRegistry(String),
    #[error("Daemon state I/O failed during {operation} for {path} (errno {code}).")]
    IoFailure { operation: String, path: String, code: i32 },
    #[error("The daemon interprocess lock is already held: {path}")]
    LockAlreadyHeld { path: String },
    #[error("Could not prove the start identity of process {process_id}: {reason}")]
    ProcessIdentityUnavailable { process_id: i32, reason: String },
    #[error("The host does not support daemon infrastructure operation: {operation}")]
    UnsupportedPlatform { operation: String },
}

impl DaemonInfrastructureError {
    pub fn invalid_state(reason: impl Into<String>) -> Self {
        Self::InvalidState(reason.into())
    }

    pub fn invalid_registry(reason: impl Into<String>) -> Self {
        Self::InvalidRegistry(reason.into())
    }

    pub fn io_failure(operation: impl Into<String>, path: impl Into<String>, code: i32) -> Self {
        Self::IoFailure { operation: operation.into(), path: path.into(), code }
    }

    pub fn unsupported_platform(operation: impl Into<String>) -> Self {
        Self::UnsupportedPlatform { operation: operation.into() }
    }

    /// An I/O failure from a `std::io::Error`, keeping its error number (`0` when it has none).
    pub fn from_io(operation: impl Into<String>, path: impl Into<String>, error: &std::io::Error) -> Self {
        Self::io_failure(operation, path, error.raw_os_error().unwrap_or(0))
    }
}

pub type DaemonInfrastructureResult<T> = Result<T, DaemonInfrastructureError>;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_case_describes_itself_with_its_values() {
        assert_eq!(DaemonInfrastructureError::invalid_state("x").to_string(), "Invalid daemon state: x");
        assert_eq!(DaemonInfrastructureError::invalid_registry("y").to_string(), "Invalid daemon registry: y");
        assert_eq!(
            DaemonInfrastructureError::io_failure("open_lock", "/tmp/a", 13).to_string(),
            "Daemon state I/O failed during open_lock for /tmp/a (errno 13)."
        );
        assert_eq!(
            DaemonInfrastructureError::LockAlreadyHeld { path: "/tmp/l".into() }.to_string(),
            "The daemon interprocess lock is already held: /tmp/l"
        );
        assert_eq!(
            DaemonInfrastructureError::ProcessIdentityUnavailable { process_id: 7, reason: "r".into() }.to_string(),
            "Could not prove the start identity of process 7: r"
        );
        assert_eq!(
            DaemonInfrastructureError::unsupported_platform("op").to_string(),
            "The host does not support daemon infrastructure operation: op"
        );
    }
}
