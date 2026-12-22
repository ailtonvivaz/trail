//! The registry a daemon publishes once it listens: where it is, which process it is and where its
//! token is, so a client finds it, proves it is still the same process and authenticates.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use time::OffsetDateTime;
use time::format_description::FormatItem;
use time::macros::format_description;
use trail_host::paths::TrailPaths;
use trail_host::{
    DaemonInfrastructureError, DaemonInfrastructureResult, DaemonInterprocessLock, DaemonProcessIdentityLookup,
    DaemonProcessIdentityReading, DaemonProcessStartIdentity, DaemonSecureFile,
};

use crate::wire::wire_json;

/// The files of one data folder's daemon state.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonStatePaths {
    pub root_directory: PathBuf,
}

impl DaemonStatePaths {
    pub fn new(root_directory: impl Into<PathBuf>) -> Self {
        Self { root_directory: root_directory.into() }
    }

    pub fn runtime_directory(&self) -> PathBuf {
        TrailPaths::new(&self.root_directory).runtime()
    }

    pub fn credentials_directory(&self) -> PathBuf {
        self.runtime_directory().join("credentials")
    }

    pub fn startup_lock_path(&self) -> PathBuf {
        self.runtime_directory().join("startup.lock")
    }

    pub fn daemon_lock_path(&self) -> PathBuf {
        self.runtime_directory().join("daemon.lock")
    }

    pub fn registry_path(&self) -> PathBuf {
        self.runtime_directory().join("registry-v1.json")
    }

    pub fn token_relative_path(&self, daemon_boot_id: &str) -> DaemonInfrastructureResult<String> {
        if !is_safe_path_component(daemon_boot_id) {
            return Err(DaemonInfrastructureError::invalid_registry("invalid_daemon_boot_id"));
        }
        Ok(format!("credentials/{daemon_boot_id}.token"))
    }

    pub fn token_path(&self, daemon_boot_id: &str) -> DaemonInfrastructureResult<PathBuf> {
        self.token_path_for_relative(&self.token_relative_path(daemon_boot_id)?)
    }

    /// The token file a registry names; a path that leaves `credentials/` is refused.
    pub fn token_path_for_relative(&self, relative_path: &str) -> DaemonInfrastructureResult<PathBuf> {
        let invalid = || DaemonInfrastructureError::invalid_registry("invalid_token_relative_path");
        let component = relative_path
            .strip_prefix("credentials/")
            .and_then(|rest| rest.strip_suffix(".token"))
            .ok_or_else(invalid)?;
        if !is_safe_path_component(component) || relative_path != format!("credentials/{component}.token") {
            return Err(invalid());
        }
        let resolved = trail_host::paths::standardized(&self.runtime_directory().join(relative_path));
        if resolved.parent() != Some(trail_host::paths::standardized(&self.credentials_directory()).as_path()) {
            return Err(DaemonInfrastructureError::invalid_registry("token_path_escapes_runtime_root"));
        }
        Ok(resolved)
    }
}

fn is_safe_path_component(value: &str) -> bool {
    !value.is_empty()
        && value.bytes().all(|character| character.is_ascii_alphanumeric() || matches!(character, b'-' | b'.' | b'_'))
}

/// The protocol a registry's daemon speaks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegistryProtocolVersion {
    pub major: u16,
    pub minor: u16,
}

impl From<trail_api::ProtocolVersion> for RegistryProtocolVersion {
    fn from(version: trail_api::ProtocolVersion) -> Self {
        Self { major: version.major, minor: version.minor }
    }
}

/// What a listening daemon publishes about itself.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DaemonRegistry {
    #[serde(rename = "schemaVersion")]
    pub schema_version: u16,
    #[serde(rename = "protocolVersion")]
    pub protocol_version: RegistryProtocolVersion,
    pub pid: i32,
    #[serde(rename = "processStartIdentity")]
    pub process_start_identity: DaemonProcessStartIdentity,
    #[serde(rename = "daemonBootId")]
    pub daemon_boot_id: String,
    #[serde(rename = "baseUrl")]
    pub base_url: String,
    #[serde(rename = "canonicalHost")]
    pub canonical_host: String,
    #[serde(rename = "tokenRelativePath")]
    pub token_relative_path: String,
    #[serde(rename = "createdAt", with = "registry_date")]
    pub created_at: OffsetDateTime,
    #[serde(rename = "readyAt", with = "registry_date")]
    pub ready_at: OffsetDateTime,
    #[serde(rename = "buildIdentity", default, skip_serializing_if = "Option::is_none")]
    pub build_identity: Option<String>,
    #[serde(rename = "productVersion", default, skip_serializing_if = "Option::is_none")]
    pub product_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executable: Option<String>,
}

impl DaemonRegistry {
    pub const CURRENT_SCHEMA_VERSION: u16 = 1;

    /// A registry of the current schema with no build, version or executable recorded.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        protocol_version: RegistryProtocolVersion,
        pid: i32,
        process_start_identity: DaemonProcessStartIdentity,
        daemon_boot_id: impl Into<String>,
        base_url: impl Into<String>,
        canonical_host: impl Into<String>,
        token_relative_path: impl Into<String>,
        created_at: OffsetDateTime,
        ready_at: OffsetDateTime,
    ) -> Self {
        Self {
            schema_version: Self::CURRENT_SCHEMA_VERSION,
            protocol_version,
            pid,
            process_start_identity,
            daemon_boot_id: daemon_boot_id.into(),
            base_url: base_url.into(),
            canonical_host: canonical_host.into(),
            token_relative_path: token_relative_path.into(),
            created_at,
            ready_at,
            build_identity: None,
            product_version: None,
            executable: None,
        }
    }
}

/// Dates as `2026-01-02T03:04:05Z`: seconds, no fraction. A date with an offset is read too.
mod registry_date {
    use super::*;

    const UTC: &[FormatItem<'static>] = format_description!("[year]-[month]-[day]T[hour]:[minute]:[second]Z");
    const OFFSET: &[FormatItem<'static>] = format_description!(
        "[year]-[month]-[day]T[hour]:[minute]:[second][offset_hour sign:mandatory]:[offset_minute]"
    );

    pub(super) fn text(date: &OffsetDateTime) -> Option<String> {
        date.to_offset(time::UtcOffset::UTC).format(UTC).ok()
    }

    pub(super) fn parse(text: &str) -> Option<OffsetDateTime> {
        time::PrimitiveDateTime::parse(text, UTC)
            .map(|date| date.assume_utc())
            .or_else(|_| OffsetDateTime::parse(text, OFFSET))
            .ok()
    }

    pub(super) fn serialize<S: Serializer>(date: &OffsetDateTime, serializer: S) -> Result<S::Ok, S::Error> {
        let text = text(date).ok_or_else(|| serde::ser::Error::custom("the date has no ISO 8601 form"))?;
        serializer.serialize_str(&text)
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<OffsetDateTime, D::Error> {
        let text = String::deserialize(deserializer)?;
        parse(&text).ok_or_else(|| serde::de::Error::custom(format!("Expected date string to be ISO8601-formatted: {text}")))
    }
}

/// What the process a registry names is now.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonRegistryIdentityStatus {
    Matching,
    StaleProven,
}

/// Reads, writes and cleans up a data folder's registry.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonRegistryStore {
    pub paths: DaemonStatePaths,
}

impl DaemonRegistryStore {
    const MAXIMUM_REGISTRY_BYTE_COUNT: usize = 64 * 1_024;

    pub fn new(paths: DaemonStatePaths) -> Self {
        Self { paths }
    }

    /// Validates `registry`, then replaces the registry file with it.
    pub fn write(&self, registry: &DaemonRegistry) -> DaemonInfrastructureResult<()> {
        self.validate(registry)?;
        let data = wire_json(registry)
            .map_err(|error| DaemonInfrastructureError::invalid_registry(format!("json_encode_failed_{error}")))?;
        DaemonSecureFile::write_atomically(data.as_bytes(), &self.paths.registry_path())
    }

    pub fn read(&self) -> DaemonInfrastructureResult<DaemonRegistry> {
        let data = DaemonSecureFile::read_user_only(&self.paths.registry_path(), Self::MAXIMUM_REGISTRY_BYTE_COUNT)?;
        let registry: DaemonRegistry = serde_json::from_slice(&data)
            .map_err(|error| DaemonInfrastructureError::invalid_registry(format!("json_decode_failed_{error}")))?;
        self.validate(&registry)?;
        Ok(registry)
    }

    pub fn identity_status(
        &self,
        registry: &DaemonRegistry,
        reader: &dyn DaemonProcessIdentityReading,
    ) -> DaemonInfrastructureResult<DaemonRegistryIdentityStatus> {
        Ok(match reader.lookup(registry.pid)? {
            DaemonProcessIdentityLookup::NotRunning => DaemonRegistryIdentityStatus::StaleProven,
            DaemonProcessIdentityLookup::Running(observed) => {
                if observed == registry.process_start_identity {
                    DaemonRegistryIdentityStatus::Matching
                } else {
                    DaemonRegistryIdentityStatus::StaleProven
                }
            }
        })
    }

    /// Removes the registry and its token when the process it names is proven gone, reading the
    /// registry twice under the start lock so a daemon that published in between is never removed.
    /// Returns whether it removed them.
    pub fn remove_stale_state_if_proven(
        &self,
        lock: &DaemonInterprocessLock,
        reader: &dyn DaemonProcessIdentityReading,
    ) -> DaemonInfrastructureResult<bool> {
        if !lock.is_held()
            || trail_host::paths::standardized(lock.lock_path())
                != trail_host::paths::standardized(&self.paths.startup_lock_path())
        {
            return Err(DaemonInfrastructureError::invalid_state("matching_startup_lock_is_required"));
        }
        let first = self.read()?;
        if self.identity_status(&first, reader)? != DaemonRegistryIdentityStatus::StaleProven {
            return Ok(false);
        }
        let current = self.read()?;
        if current != first {
            return Err(DaemonInfrastructureError::invalid_state("registry_changed_during_stale_cleanup"));
        }
        if self.identity_status(&current, reader)? != DaemonRegistryIdentityStatus::StaleProven {
            return Ok(false);
        }
        let token_path = self.paths.token_path_for_relative(&current.token_relative_path)?;
        DaemonSecureFile::remove_if_present(&self.paths.registry_path())?;
        DaemonSecureFile::remove_if_present(&token_path)?;
        Ok(true)
    }

    pub fn validate(&self, registry: &DaemonRegistry) -> DaemonInfrastructureResult<()> {
        let invalid = DaemonInfrastructureError::invalid_registry;
        if registry.schema_version != DaemonRegistry::CURRENT_SCHEMA_VERSION {
            return Err(invalid("unsupported_schema_version"));
        }
        if registry.pid <= 0 {
            return Err(invalid("non_positive_pid"));
        }
        if registry.process_start_identity.process_id != registry.pid {
            return Err(invalid("process_identity_pid_mismatch"));
        }
        let expected_relative_path = self.paths.token_relative_path(&registry.daemon_boot_id)?;
        if registry.token_relative_path != expected_relative_path {
            return Err(invalid("unexpected_token_relative_path"));
        }
        if registry.created_at > registry.ready_at {
            return Err(invalid("ready_at_precedes_created_at"));
        }
        match exact_loopback_port(&registry.base_url) {
            Some(port) if registry.canonical_host == format!("127.0.0.1:{port}") => Ok(()),
            _ => Err(invalid("base_url_is_not_exact_loopback")),
        }
    }
}

/// The port of `http://127.0.0.1:<port>` with an optional `/`, nothing else.
fn exact_loopback_port(base_url: &str) -> Option<u16> {
    let rest = base_url.strip_prefix("http://127.0.0.1:")?;
    let digits = rest.strip_suffix('/').unwrap_or(rest);
    if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) || digits.starts_with('0') {
        return None;
    }
    let port: u16 = digits.parse().ok()?;
    (port >= 1).then_some(port)
}

/// The registry file of a data folder, for the tests and tools that look at it.
pub fn registry_file(root_directory: &Path) -> PathBuf {
    DaemonStatePaths::new(root_directory).registry_path()
}
