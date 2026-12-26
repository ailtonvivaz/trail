//! What one daemon boot owns on disk: the lifetime lock, the per-boot token and the registry it
//! publishes once listening. A manual start refuses to run beside a live daemon and removes the
//! state of a dead one only when its death is proven.

use std::sync::Mutex;
use std::time::SystemTime;

use time::OffsetDateTime;
use trail_api::ProtocolVersion;
use trail_host::paths::current_executable;
use trail_host::{
    DaemonInfrastructureError, DaemonInfrastructureResult, DaemonInterprocessLock, DaemonProcessStartIdentity,
    DaemonSecureFile, SystemDaemonProcessIdentityReader, current_process_id,
};
use trail_logging::{Area, LogValue, Logger};

use super::TrailDaemonConfiguration;
use crate::infrastructure::{
    DaemonBearerToken, DaemonRegistry, DaemonRegistryStore, DaemonStatePaths, DaemonTokenStore,
};
use crate::locking::locked;

static LOG: Logger = Logger::new(Area::Daemon, "boot-resources");

#[derive(Default)]
struct BootState {
    registry: Option<DaemonRegistry>,
    cleaned: bool,
}

pub struct DaemonBootResources {
    pub configuration: TrailDaemonConfiguration,
    pub paths: DaemonStatePaths,
    pub daemon_boot_id: String,
    pub process_id: i32,
    pub process_start_identity: DaemonProcessStartIdentity,
    pub bearer_token: DaemonBearerToken,
    pub created_at: OffsetDateTime,
    daemon_lock: DaemonInterprocessLock,
    token_store: DaemonTokenStore,
    registry_store: DaemonRegistryStore,
    state: Mutex<BootState>,
}

impl Drop for DaemonBootResources {
    fn drop(&mut self) {
        let cleaned = locked(&self.state).cleaned;
        debug_assert!(cleaned || std::thread::panicking(), "DaemonBootResources must be cleaned explicitly.");
    }
}

impl DaemonBootResources {
    /// Takes the data folder for this boot: the lifetime lock, then a fresh token.
    pub fn prepare(configuration: TrailDaemonConfiguration) -> DaemonInfrastructureResult<Self> {
        let paths = DaemonStatePaths::new(&configuration.data_directory);
        let process_reader = SystemDaemonProcessIdentityReader;
        let mut startup_lock: Option<DaemonInterprocessLock> = None;
        if !configuration.managed_launch {
            let acquired = DaemonInterprocessLock::acquire(&paths.startup_lock_path())?;
            let checked = (|| {
                if paths.registry_path().exists() {
                    let store = DaemonRegistryStore::new(paths.clone());
                    let removed = store.remove_stale_state_if_proven(&acquired, &process_reader)?;
                    if !removed {
                        return Err(DaemonInfrastructureError::invalid_state("daemon_already_running"));
                    }
                }
                Ok(())
            })();
            if let Err(error) = checked {
                acquired.release()?;
                return Err(error);
            }
            startup_lock = Some(acquired);
        }
        let daemon_lock = match DaemonInterprocessLock::acquire(&paths.daemon_lock_path()) {
            Ok(daemon_lock) => daemon_lock,
            Err(error) => {
                if let Some(startup_lock) = &startup_lock {
                    startup_lock.release()?;
                }
                return Err(error);
            }
        };
        if let Some(startup_lock) = startup_lock.take()
            && let Err(error) = startup_lock.release()
        {
            daemon_lock.release()?;
            return Err(error);
        }
        let daemon_boot_id = uuid::Uuid::new_v4().to_string();
        let token_path = match paths.token_path(&daemon_boot_id) {
            Ok(token_path) => token_path,
            Err(error) => {
                daemon_lock.release()?;
                return Err(error);
            }
        };
        let token_store = DaemonTokenStore::new(token_path.clone());
        let prepared = token_store.create_per_boot_token().and_then(|token| {
            let identity = process_reader.current()?;
            Ok((token, identity))
        });
        match prepared {
            Ok((bearer_token, process_start_identity)) => Ok(Self {
                configuration,
                registry_store: DaemonRegistryStore::new(paths.clone()),
                paths,
                daemon_boot_id,
                process_id: current_process_id(),
                process_start_identity,
                bearer_token,
                created_at: OffsetDateTime::now_utc(),
                daemon_lock,
                token_store,
                state: Mutex::new(BootState::default()),
            }),
            Err(error) => {
                if let Err(removal) = DaemonSecureFile::remove_if_present(&token_path) {
                    LOG.debug(
                        "Failed to remove a partial per-boot token.",
                        &[("path", LogValue::private(token_path.display())), ("error", LogValue::error(&removal))],
                    );
                }
                daemon_lock.release()?;
                Err(error)
            }
        }
    }

    /// Writes the registry clients find the daemon by, once it listens on `port`.
    pub fn publish_ready(&self, port: i64, ready_at: SystemTime) -> DaemonInfrastructureResult<DaemonRegistry> {
        if !(1..=65_535).contains(&port) {
            return Err(DaemonInfrastructureError::invalid_state("listener_port_is_invalid"));
        }
        let mut registry = DaemonRegistry::new(
            ProtocolVersion::CURRENT.into(),
            self.process_id,
            self.process_start_identity.clone(),
            self.daemon_boot_id.clone(),
            format!("http://127.0.0.1:{port}"),
            format!("127.0.0.1:{port}"),
            self.paths.token_relative_path(&self.daemon_boot_id)?,
            self.created_at,
            OffsetDateTime::from(ready_at),
        );
        registry.product_version = Some(env!("CARGO_PKG_VERSION").to_owned());
        registry.executable = current_executable().map(|executable| executable.display().to_string());
        self.registry_store.write(&registry)?;
        let mut state = locked(&self.state);
        assert!(state.registry.is_none(), "The daemon registry can only be published once.");
        state.registry = Some(registry.clone());
        Ok(registry)
    }

    /// Removes the registry (when it is still this boot's), the token and the lifetime lock. Runs
    /// once; later calls do nothing. Returns what could not be cleaned.
    pub fn cleanup(&self) -> Vec<String> {
        let published = {
            let mut state = locked(&self.state);
            if state.cleaned {
                return Vec::new();
            }
            state.cleaned = true;
            state.registry.clone()
        };
        let mut failures = Vec::new();
        if let Some(published) = published {
            let removed = (|| {
                if self.paths.registry_path().exists() {
                    let current = self.registry_store.read()?;
                    if current.daemon_boot_id != published.daemon_boot_id {
                        return Err(DaemonInfrastructureError::invalid_state("registry_boot_changed_before_cleanup"));
                    }
                    DaemonSecureFile::remove_if_present(&self.paths.registry_path())?;
                }
                Ok(())
            })();
            if let Err(error) = removed {
                failures.push(format!("registry:{error}"));
                LOG.debug("Daemon registry cleanup failed.", &[("error", LogValue::error(&error))]);
            }
        }
        if let Err(error) = DaemonSecureFile::remove_if_present(&self.token_store.token_path) {
            failures.push(format!("token:{error}"));
            LOG.debug("Daemon token cleanup failed.", &[("error", LogValue::error(&error))]);
        }
        if let Err(error) = self.daemon_lock.release() {
            failures.push(format!("lock:{error}"));
            LOG.debug("Daemon lifetime lock release failed.", &[("error", LogValue::error(&error))]);
        }
        failures
    }
}
