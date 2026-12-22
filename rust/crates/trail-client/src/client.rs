//! The client a surface holds: it reaches one daemon, starting it when needed, and hands out the wire
//! of that daemon's endpoint.

use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use trail_api::ClientKind;
use trail_host::paths::resolve_data_home;

use crate::identity::TrailClientIdentity;
use crate::installation::{Notice, TrailCommandLink, current_executable, resolve_daemon_executable};
use crate::lifecycle::{
    DaemonLifecycle, DaemonStatus, LoadedDaemonState, RunningDaemon, TrailClientDaemonLifecycle, public_identity,
};
use crate::timing::{TrailClientTiming, phase_name};
use crate::wire::{ConnectionPool, DaemonWire};
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailClientConfiguration {
    pub data_directory: PathBuf,
    pub daemon_executable: Option<PathBuf>,
    pub ensure_timeout: Duration,
}

impl TrailClientConfiguration {
    pub const ENSURE_TIMEOUT: Duration = Duration::from_secs(15);

    pub fn new(data_directory: impl AsRef<Path>, daemon_executable: Option<PathBuf>) -> Self {
        Self {
            data_directory: absolute(data_directory.as_ref()),
            daemon_executable: daemon_executable.as_deref().map(absolute),
            ensure_timeout: Self::ENSURE_TIMEOUT,
        }
    }

    pub fn logs_directory(&self) -> PathBuf {
        trail_host::paths::TrailPaths::new(&self.data_directory).logs()
    }

    /// A release build shares one folder; a development build gets the folder of the traild it starts,
    /// so builds from different worktrees never meet the same daemon.
    pub fn development_default(environment: &dyn Fn(&str) -> Option<String>, home_directory: &Path) -> Self {
        let daemon_executable =
            environment("TRAIL_DAEMON_EXECUTABLE").filter(|value| !value.is_empty()).map(PathBuf::from);
        let started = resolve_daemon_executable(daemon_executable.as_deref(), current_executable().as_deref());
        let data_directory =
            resolve_data_home(environment, home_directory, started.as_deref(), cfg!(debug_assertions));
        Self::new(data_directory, daemon_executable)
    }
}

fn absolute(path: &Path) -> PathBuf {
    std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf())
}

/// The first coexistence notice a client observes is told once.
#[derive(Default)]
struct NoticeStore {
    notice: Option<Notice>,
    consumed: bool,
}

struct Shared {
    lifecycle: Arc<dyn TrailClientDaemonLifecycle>,
    connections: Arc<ConnectionPool>,
    name: Mutex<Option<String>>,
    notices: Mutex<NoticeStore>,
    observations: crate::observations::LiveConnectionStore,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Cheap to clone: every clone shares the connections, the name and the notices.
#[derive(Clone)]
pub struct TrailClient {
    pub configuration: TrailClientConfiguration,
    pub client_kind: ClientKind,
    pub client_instance_id: String,
    shared: Arc<Shared>,
}

impl TrailClient {
    /// A client of the local daemon. Nothing is read or started until the first call.
    pub fn new(
        configuration: TrailClientConfiguration,
        client_kind: ClientKind,
        client_instance_id: impl Into<String>,
    ) -> Self {
        let lifecycle = Arc::new(DaemonLifecycle::new(configuration.clone()));
        Self::with_lifecycle(configuration, client_kind, client_instance_id, lifecycle)
    }

    pub fn with_lifecycle(
        configuration: TrailClientConfiguration,
        client_kind: ClientKind,
        client_instance_id: impl Into<String>,
        lifecycle: Arc<dyn TrailClientDaemonLifecycle>,
    ) -> Self {
        Self {
            configuration,
            client_kind,
            client_instance_id: client_instance_id.into(),
            shared: Arc::new(Shared {
                lifecycle,
                connections: Arc::default(),
                name: Mutex::new(None),
                notices: Mutex::default(),
                observations: Default::default(),
            }),
        }
    }

    pub(crate) fn live_connections(&self) -> &crate::observations::LiveConnectionStore {
        &self.shared.observations
    }

    /// A local client of who `identity` says it is: its kind, instance id and name.
    pub fn identified(configuration: TrailClientConfiguration, identity: &TrailClientIdentity) -> Self {
        let client = Self::new(configuration, identity.kind, identity.instance_id.clone());
        client.set_client_name(identity.name.as_deref());
        client
    }

    /// The first coexistence notice observed by this client, once.
    pub fn take_daemon_notice(&self) -> Option<Notice> {
        let mut store = locked(&self.shared.notices);
        let notice = store.notice.take()?;
        store.consumed = true;
        Some(notice)
    }

    /// The display name sent with every request; `None` sends none and the daemon falls back to the
    /// client kind.
    pub fn client_name(&self) -> Option<String> {
        locked(&self.shared.name).clone()
    }

    /// Renames the client for every later request, in every clone of it (the MCP server learns its
    /// agent's name only at `initialize`). A connection already open keeps the name it opened with.
    pub fn set_client_name(&self, name: Option<&str>) {
        *locked(&self.shared.name) = name.and_then(TrailClientIdentity::sanitized_name);
    }

    /// Read-only inspection. It never creates daemon state or starts `traild`.
    pub async fn daemon_status(&self) -> DaemonStatus {
        self.shared.lifecycle.status().await
    }

    /// Health of the daemon that is already registered. It never starts `traild`; `None` means no live
    /// registered daemon exists.
    pub async fn daemon_health(&self) -> TrailClientResult<Option<trail_api::HealthResponse>> {
        self.with_existing_endpoint(|endpoint| async move {
            let boot_id = endpoint.daemon_boot_id.clone();
            let health = self.wire(endpoint).get_health().await?;
            if health.daemon_boot_id != boot_id {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    "The daemon health response does not match the registered boot.",
                )
                .retryable(true)
                .detail("reason", "daemon_boot_identity_mismatch"));
            }
            Ok(health)
        })
        .await
    }

    /// Resolves or starts one daemon and returns only its public identity.
    pub async fn ensure_daemon(&self) -> TrailClientResult<RunningDaemon> {
        Ok(public_identity(&self.ensure_daemon_state().await?.registry))
    }

    /// Requests shutdown only when a verified daemon already exists. It never starts one. `None` means
    /// there was no live registered daemon to stop.
    pub async fn shutdown_daemon(&self) -> TrailClientResult<Option<trail_api::ShutdownResponse>> {
        self.with_existing_endpoint(|endpoint| async move { self.wire(endpoint).shutdown_daemon().await }).await
    }

    pub async fn ensure_daemon_state(&self) -> TrailClientResult<LoadedDaemonState> {
        // A release client re-points a broken `trail` command link once per process (never creates one).
        TrailCommandLink::repair_once_per_process(TrailCommandLink::current);
        let state = self.shared.lifecycle.ensure().await?;
        if let Some(notice) = state.notice {
            let mut store = locked(&self.shared.notices);
            if !store.consumed && store.notice.is_none() {
                store.notice = Some(notice);
            }
        }
        Ok(state)
    }

    /// The wire of `endpoint`, on this client's connections.
    pub fn wire(&self, endpoint: DaemonEndpoint) -> DaemonWire {
        DaemonWire::with_pool(endpoint, self.shared.connections.clone())
    }

    /// Performs one operation with a ready endpoint. A 401 consumes exactly one credential refresh:
    /// `ensure` reloads registry and token and the operation is attempted once more.
    pub async fn with_ensured_endpoint<T, F, Fut>(&self, operation: F) -> TrailClientResult<T>
    where
        F: Fn(DaemonEndpoint) -> Fut,
        Fut: Future<Output = TrailClientResult<T>>,
    {
        let timing = TrailClientTiming::shared();
        let initial = timing.measure(phase_name::ENSURE, self.ensure_daemon_state()).await?;
        let first = operation(initial.endpoint.naming(self.client_name()));
        match timing.measure(phase_name::OPERATION, first).await {
            Err(error) if error.code == TrailClientErrorCode::Unauthenticated => {
                let refreshed = timing.measure(phase_name::ENSURE, self.ensure_daemon_state()).await?;
                let again = operation(refreshed.endpoint.naming(self.client_name()));
                timing.measure(phase_name::OPERATION, again).await
            }
            result => result,
        }
    }

    /// `with_ensured_endpoint` for a REST operation:
    /// `client.call(|wire| async move { wire.list_devices(..).await })`.
    pub async fn call<T, F, Fut>(&self, operation: F) -> TrailClientResult<T>
    where
        F: Fn(DaemonWire) -> Fut,
        Fut: Future<Output = TrailClientResult<T>>,
    {
        let timing = TrailClientTiming::shared();
        self.with_ensured_endpoint(|endpoint| {
            operation(timing.measure_synchronously(phase_name::MAKE_CLIENT, || self.wire(endpoint)))
        })
        .await
    }

    /// Existing-only variant used by shutdown. Reloading after a 401 is allowed, spawning is not.
    pub async fn with_existing_endpoint<T, F, Fut>(&self, operation: F) -> TrailClientResult<Option<T>>
    where
        F: Fn(DaemonEndpoint) -> Fut,
        Fut: Future<Output = TrailClientResult<T>>,
    {
        let Some(initial) = self.shared.lifecycle.existing_endpoint().await? else { return Ok(None) };
        match operation(initial.endpoint.naming(self.client_name())).await {
            Err(error) if error.code == TrailClientErrorCode::Unauthenticated => {
                let Some(refreshed) = self.shared.lifecycle.existing_endpoint().await? else { return Ok(None) };
                operation(refreshed.endpoint.naming(self.client_name())).await.map(Some)
            }
            result => result.map(Some),
        }
    }
}

/// The device selector a call sends. Only a default binds to the client's session; an explicit target
/// is kept for that call alone.
pub fn session_device_selector(
    explicit: Option<&str>,
    environment: Option<&str>,
    client_instance_id: Option<&str>,
    parameter: &str,
) -> TrailClientResult<String> {
    let invalid = |message: String| TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
    if let Some(explicit) = explicit {
        if explicit.is_empty() {
            return Err(invalid(format!("{parameter} must not be empty.")));
        }
        return Ok(explicit.to_owned());
    }
    let selector = environment.unwrap_or("@started");
    if selector.is_empty() {
        return Err(invalid("TRAIL_DEVICE must not be empty.".to_owned()));
    }
    Ok(match client_instance_id {
        Some(client) => format!("@session:{client}:{selector}"),
        None => selector.to_owned(),
    })
}
