//! The daemon's on-disk presence as a client reads it: the registry, the credential it points at, and
//! the cleanup of a registry whose daemon is gone.

use serde::Deserialize;
use time::OffsetDateTime;
use trail_api::ProtocolVersion;
use trail_host::identity::IdentityEvidence;
use trail_host::paths::TrailPaths;
use trail_host::secure_fs;
use trail_logging::{Area, LogValue, Logger};

use super::dependencies::ProcessIdentityReading;
use super::startup_lock::StartupLock;
use crate::installation::{Notice, TrailProductVersion};
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "daemon-state");

const CURRENT_SCHEMA_VERSION: u16 = 1;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct DaemonRegistry {
    #[serde(rename = "schemaVersion")]
    pub schema_version: u16,
    #[serde(rename = "protocolVersion")]
    pub protocol_version: ProtocolVersion,
    pub pid: i32,
    #[serde(rename = "processStartIdentity")]
    pub process_start_identity: String,
    #[serde(rename = "daemonBootId")]
    pub daemon_boot_id: String,
    #[serde(rename = "baseUrl")]
    pub base_url: String,
    #[serde(rename = "canonicalHost")]
    pub canonical_host: String,
    #[serde(rename = "tokenRelativePath")]
    pub token_relative_path: String,
    #[serde(rename = "createdAt", with = "time::serde::rfc3339")]
    pub created_at: OffsetDateTime,
    #[serde(rename = "readyAt", with = "time::serde::rfc3339")]
    pub ready_at: OffsetDateTime,
    /// Which traild build registered; absent from a daemon too old to say.
    #[serde(rename = "buildIdentity", default)]
    pub build_identity: Option<String>,
    #[serde(rename = "productVersion", default)]
    pub product_version: Option<TrailProductVersion>,
    #[serde(default)]
    pub executable: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoadedDaemonState {
    pub registry: DaemonRegistry,
    pub endpoint: DaemonEndpoint,
    pub notice: Option<Notice>,
}

#[derive(Debug, Clone)]
pub struct DaemonStateStore {
    pub paths: TrailPaths,
}

impl DaemonStateStore {
    pub fn new(paths: TrailPaths) -> Self {
        Self { paths }
    }

    pub fn load_registry(&self) -> TrailClientResult<Option<DaemonRegistry>> {
        let path = self.paths.registry();
        if !path.exists() {
            return Ok(None);
        }
        let data = self.secure_read(&path)?;
        let registry: DaemonRegistry = serde_json::from_slice(&data)
            .map_err(|_| unavailable("The daemon registry is invalid.").detail("reason", "registry_decode_failed"))?;
        self.validate(&registry)?;
        Ok(Some(registry))
    }

    pub fn load_exactly(&self, expected: &DaemonRegistry) -> TrailClientResult<LoadedDaemonState> {
        let registry = match self.load_registry()? {
            Some(registry) if registry == *expected => registry,
            _ => {
                return Err(
                    unavailable("The daemon registry changed while its credential was being loaded.").retryable(true)
                );
            }
        };
        let token_path = self.validate(&registry)?;
        self.validate_secure_directory(&self.paths.credentials())?;
        let data = self.secure_read(&token_path)?;
        let token = String::from_utf8(data)
            .ok()
            .filter(|token| token.len() == 64 && token.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')))
            .ok_or_else(|| unavailable("The daemon credential is invalid."))?;
        let endpoint = DaemonEndpoint {
            base_url: registry.base_url.clone(),
            canonical_host: registry.canonical_host.clone(),
            bearer_token: token,
            daemon_boot_id: registry.daemon_boot_id.clone(),
            process_id: registry.pid,
            protocol_version: registry.protocol_version,
            client_name: None,
        };
        Ok(LoadedDaemonState { registry, endpoint, notice: None })
    }

    pub fn remove_stale_state_if_proven(
        &self,
        stale: &DaemonRegistry,
        lock: &StartupLock,
        identity_reader: &dyn ProcessIdentityReading,
    ) -> TrailClientResult<bool> {
        if lock.path() != self.paths.startup_lock() {
            return Err(TrailClientError::new(
                TrailClientErrorCode::Internal,
                "The startup lock is required before stale daemon cleanup.",
            ));
        }
        let changed = || unavailable("The daemon registry changed during stale-state cleanup.").retryable(true);
        let first = self.load_registry()?.filter(|registry| registry == stale).ok_or_else(changed)?;
        if identity_reader.evidence(first.pid, &first.process_start_identity) != IdentityEvidence::MismatchProven {
            return Ok(false);
        }
        // Re-read and prove the process mismatch a second time while startup.lock is held. A PID may
        // be reused and a different client may have published a new registry between the initial
        // observation and lock acquisition.
        let current = self.load_registry()?.filter(|registry| *registry == first).ok_or_else(changed)?;
        if identity_reader.evidence(current.pid, &current.process_start_identity) != IdentityEvidence::MismatchProven {
            return Ok(false);
        }
        let token_path = self.validate(&current)?;
        for path in [self.paths.registry(), token_path] {
            secure_fs::remove_if_present(&path).map_err(|error| {
                LOG.debug("Stale daemon state could not be removed.", &[("cause", LogValue::private(&error))]);
                unavailable("Stale daemon state could not be removed.").detail("reason", "state_unlink_failed")
            })?;
        }
        Ok(true)
    }

    fn validate(&self, registry: &DaemonRegistry) -> TrailClientResult<std::path::PathBuf> {
        let invalid = |field: &str| unavailable("The daemon registry failed validation.").detail("field", field);
        if registry.schema_version != CURRENT_SCHEMA_VERSION
            || registry.pid <= 0
            || process_identity_pid(&registry.process_start_identity) != Some(registry.pid)
            || !is_safe_path_component(&registry.daemon_boot_id)
            || registry.created_at > registry.ready_at
        {
            return Err(invalid("metadata"));
        }
        let port = registry
            .base_url
            .strip_prefix("http://127.0.0.1:")
            .map(|rest| rest.strip_suffix('/').unwrap_or(rest))
            .filter(|port| !port.starts_with('0') && port.bytes().all(|byte| byte.is_ascii_digit()))
            .and_then(|port| port.parse::<u16>().ok());
        match port {
            Some(port) if registry.canonical_host == format!("127.0.0.1:{port}") => {}
            _ => return Err(invalid("loopback_endpoint")),
        }
        if registry.token_relative_path != format!("credentials/{}.token", registry.daemon_boot_id) {
            return Err(invalid("token_path"));
        }
        let token_path = self.paths.credentials().join(format!("{}.token", registry.daemon_boot_id));
        self.validate_secure_directory(&self.paths.runtime())?;
        Ok(token_path)
    }

    fn secure_read(&self, path: &std::path::Path) -> TrailClientResult<Vec<u8>> {
        secure_fs::read_private_file(path).map_err(|error| {
            LOG.debug("A protected daemon state file was refused.", &[("cause", LogValue::private(&error))]);
            match error {
                trail_host::HostError::Unsafe(_) => {
                    unavailable("A protected daemon state file has unsafe ownership or permissions.")
                }
                trail_host::HostError::Io { operation: "open state file", .. } => {
                    unavailable("A protected daemon state file could not be opened.")
                }
                _ => unavailable("A protected daemon state file could not be read."),
            }
        })
    }

    fn validate_secure_directory(&self, path: &std::path::Path) -> TrailClientResult<()> {
        // What is inside is checked file by file, so nothing another account left there is used.
        let checked =
            secure_fs::close_if_opened_from_above(path).and_then(|()| secure_fs::validate_private_directory(path));
        checked.map_err(|error| {
            LOG.debug("The daemon state directory was refused.", &[("cause", LogValue::private(&error))]);
            unavailable("The daemon state directory has unsafe ownership or permissions.")
        })
    }
}

fn unavailable(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, message)
}

/// The PID a start identity names, when the identity is well formed.
fn process_identity_pid(identity: &str) -> Option<i32> {
    let parts: Vec<&str> = identity.split(':').collect();
    // Only the canonical decimal form counts: no sign, no leading zero.
    let number = |text: &str| text.parse::<u64>().ok().filter(|value| value.to_string() == text);
    let pid = |text: &str| number(text).and_then(|value| i32::try_from(value).ok()).filter(|value| *value > 0);
    match parts.as_slice() {
        ["darwin", process, seconds, microseconds] => {
            number(seconds)?;
            number(microseconds).filter(|value| *value < 1_000_000)?;
            pid(process)
        }
        ["linux" | "windows", process, ticks] => {
            number(ticks)?;
            pid(process)
        }
        _ => None,
    }
}

fn is_safe_path_component(value: &str) -> bool {
    !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-._".contains(&byte))
}
