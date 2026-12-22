//! The daemon's on-disk presence: locks, credential and registry.
//!
//! A client finds the daemon through `runtime/registry-v1.json` and authenticates with the token
//! the registry points at. The registry is written only once the listener accepts connections,
//! so a client that reads it can connect. On the way out the registry goes first (only if it is
//! still this boot's), then the token, then the lock, so a client never finds a registry whose
//! credential is already gone while the daemon still holds the lock.

use serde_json::json;
use std::path::PathBuf;
use trail_api::ProtocolVersion;
use trail_host::identity::{self, IdentityEvidence};
use trail_host::lock::{self, HeldLock};
use trail_host::paths::TrailPaths;
use trail_host::secure_fs;

#[derive(Debug, thiserror::Error)]
pub enum BootError {
    #[error("another Trail daemon is running for this data folder")]
    AlreadyRunning,
    #[error(transparent)]
    Host(#[from] trail_host::HostError),
    #[error("the daemon registry could not be encoded: {0}")]
    Encode(#[from] serde_json::Error),
}

pub struct BootResources {
    pub paths: TrailPaths,
    pub boot_id: String,
    pub token: String,
    created_at: String,
    daemon_lock: Option<HeldLock>,
}

impl BootResources {
    /// Prepares the runtime folder, takes the locks and writes the credential.
    ///
    /// A daemon started by hand takes `startup.lock` itself and removes a registry left by a
    /// daemon that is proven gone; one started by a client (`managed`) runs under the client's
    /// startup lock, and the client already did that cleanup.
    pub fn prepare(paths: TrailPaths, managed: bool) -> Result<Self, BootError> {
        secure_fs::create_private_directory(&paths.runtime())?;
        secure_fs::create_private_directory(&paths.credentials())?;
        let startup = if managed {
            None
        } else {
            let held = lock::try_lock(&paths.startup_lock())?.ok_or(BootError::AlreadyRunning)?;
            remove_stale_registry(&paths)?;
            Some(held)
        };
        let daemon_lock = lock::try_lock(&paths.runtime().join("daemon.lock"))?.ok_or(BootError::AlreadyRunning)?;
        drop(startup);

        let boot_id = uuid::Uuid::new_v4().to_string();
        let token = trail_host::token::new_bearer_token()?;
        secure_fs::write_private_file(&token_path(&paths, &boot_id), token.as_bytes())?;
        Ok(Self { paths, boot_id, token, created_at: now_iso8601(), daemon_lock: Some(daemon_lock) })
    }

    /// Publishes the registry once the listener is up on `port`.
    pub fn publish_ready(&self, port: u16) -> Result<(), BootError> {
        let executable = std::env::current_exe().ok().and_then(|p| std::fs::canonicalize(p).ok());
        let pid = std::process::id();
        let registry = json!({
            "schemaVersion": 1,
            "protocolVersion": { "major": ProtocolVersion::CURRENT.major, "minor": ProtocolVersion::CURRENT.minor },
            "pid": pid,
            "processStartIdentity": identity::current_process_start_identity().unwrap_or_default(),
            "daemonBootId": self.boot_id,
            "baseUrl": format!("http://127.0.0.1:{port}"),
            "canonicalHost": format!("127.0.0.1:{port}"),
            "tokenRelativePath": format!("credentials/{}.token", self.boot_id),
            "createdAt": self.created_at,
            "readyAt": now_iso8601(),
            "buildIdentity": identity::current_build_identity(),
            "productVersion": env!("CARGO_PKG_VERSION"),
            "executable": executable.map(|p| p.to_string_lossy().into_owned()),
        });
        // serde_json's map is ordered by key, matching the sorted keys the Swift daemon writes.
        let bytes = serde_json::to_vec_pretty(&registry)?;
        secure_fs::write_private_file(&self.paths.registry(), &bytes)?;
        Ok(())
    }

    /// Removes the registry (only if it is still this boot's), the token, then releases the lock.
    pub fn cleanup(&mut self) {
        let registry = self.paths.registry();
        match secure_fs::read_private_file(&registry) {
            Ok(bytes) => {
                let ours = serde_json::from_slice::<serde_json::Value>(&bytes)
                    .ok()
                    .and_then(|v| v.get("daemonBootId").and_then(|b| b.as_str()).map(|b| b == self.boot_id))
                    .unwrap_or(false);
                if ours && let Err(error) = secure_fs::remove_if_present(&registry) {
                    tracing::debug!(%error, "registry was not removed at shutdown");
                }
            }
            Err(error) => tracing::debug!(%error, "registry not readable at shutdown; left as is"),
        }
        if let Err(error) = secure_fs::remove_if_present(&token_path(&self.paths, &self.boot_id)) {
            tracing::debug!(%error, "token was not removed at shutdown");
        }
        self.daemon_lock.take();
    }
}

fn token_path(paths: &TrailPaths, boot_id: &str) -> PathBuf {
    paths.credentials().join(format!("{boot_id}.token"))
}

/// Removes a registry and token whose daemon is proven gone; a live one means another daemon.
fn remove_stale_registry(paths: &TrailPaths) -> Result<(), BootError> {
    let registry = paths.registry();
    if !registry.exists() {
        return Ok(());
    }
    let value: serde_json::Value = match secure_fs::read_private_file(&registry)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
    {
        Some(value) => value,
        None => {
            tracing::debug!("unreadable registry from an earlier daemon; replacing it");
            secure_fs::remove_if_present(&registry)?;
            return Ok(());
        }
    };
    let pid = value.get("pid").and_then(|p| p.as_u64()).unwrap_or(0) as u32;
    let start = value.get("processStartIdentity").and_then(|s| s.as_str()).unwrap_or("");
    match identity::evidence(pid, start) {
        IdentityEvidence::MismatchProven => {
            secure_fs::remove_if_present(&registry)?;
            if let Some(boot) = value.get("daemonBootId").and_then(|b| b.as_str())
                && boot.bytes().all(|c| c.is_ascii_alphanumeric() || b"-._".contains(&c))
            {
                secure_fs::remove_if_present(&token_path(paths, boot))?;
            }
            Ok(())
        }
        _ => Err(BootError::AlreadyRunning),
    }
}

/// UTC time as ISO-8601 without fractional seconds, as Swift's `.iso8601` strategy writes it.
pub fn now_iso8601() -> String {
    let now = time::OffsetDateTime::now_utc();
    now.format(time::macros::format_description!("[year]-[month]-[day]T[hour]:[minute]:[second]Z"))
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prepare_publish_cleanup() {
        let dir = tempfile::tempdir().unwrap();
        let paths = TrailPaths::new(dir.path());
        let mut boot = BootResources::prepare(paths.clone(), false).unwrap();
        assert!(matches!(BootResources::prepare(paths.clone(), false), Err(BootError::AlreadyRunning)));
        boot.publish_ready(43179).unwrap();
        let registry: serde_json::Value =
            serde_json::from_slice(&secure_fs::read_private_file(&paths.registry()).unwrap()).unwrap();
        assert_eq!(registry["baseUrl"], "http://127.0.0.1:43179");
        assert_eq!(registry["tokenRelativePath"], format!("credentials/{}.token", boot.boot_id));
        let token = secure_fs::read_private_file(&paths.credentials().join(format!("{}.token", boot.boot_id))).unwrap();
        assert_eq!(token.len(), 64);
        boot.cleanup();
        assert!(!paths.registry().exists());
        BootResources::prepare(paths, false).unwrap();
    }

    #[test]
    fn stale_registry_is_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let paths = TrailPaths::new(dir.path());
        secure_fs::create_private_directory(&paths.runtime()).unwrap();
        secure_fs::write_private_file(
            &paths.registry(),
            br#"{"pid":999999,"processStartIdentity":"darwin:999999:1:1","daemonBootId":"old"}"#,
        )
        .unwrap();
        BootResources::prepare(paths, false).unwrap();
    }
}
