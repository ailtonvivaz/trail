//! Idempotently discovers or starts one independent daemon.

use std::path::Path;
use std::sync::{Arc, OnceLock};

use async_trait::async_trait;
use trail_api::ProtocolVersion;
use trail_base::{ContinuousRuntimeClock, SharedClock};
use trail_host::identity::IdentityEvidence;
use trail_host::paths::TrailPaths;
use trail_logging::{Area, LogValue, Logger};

use super::dependencies::{
    DaemonHealthChecking, DaemonProcessLaunching, DaemonReplacing, ProcessIdentityReading, SystemDaemonHealthChecker,
    SystemDaemonProcessLauncher, SystemDaemonReplacer, SystemProcessIdentityReader,
};
use super::registry::{DaemonRegistry, DaemonStateStore, LoadedDaemonState};
use super::startup_lock::StartupLock;
use super::{DaemonStatus, RunningDaemon};
use crate::installation::{
    DaemonCoexistence, ExecutableOnDisk, Side, TrailInstallationChannel, TrailProduct, Verdict, current_executable,
    resolve_daemon_executable,
};
use crate::timing::{TrailClientTiming, phase_name};
use crate::{TrailClientConfiguration, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "daemon-lifecycle");

const POLL_INTERVAL_NANOSECONDS: u64 = 50_000_000;
/// How long a daemon from another build gets to shut down when asked before it is terminated; its own
/// shutdown stages are bounded, and a client waiting on it is a person waiting.
const REPLACEMENT_GRACE_NANOSECONDS: u64 = 8_000_000_000;
const SHUTDOWN_REQUEST_TIMEOUT_NANOSECONDS: u64 = 2_000_000_000;

/// `reason` detail of the error a client from a replaced build gets; long-lived clients stop on it.
pub const CLIENT_BUILD_REPLACED_REASON: &str = "client_build_replaced";

/// What a client needs of the daemon's life.
#[async_trait]
pub trait TrailClientDaemonLifecycle: Send + Sync {
    async fn status(&self) -> DaemonStatus;
    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState>;
    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>>;
}

pub struct DaemonLifecycle {
    configuration: TrailClientConfiguration,
    store: DaemonStateStore,
    clock: SharedClock,
    identity_reader: Arc<dyn ProcessIdentityReading>,
    process_launcher: Arc<dyn DaemonProcessLaunching>,
    health_checker: Arc<dyn DaemonHealthChecking>,
    replacer: Option<Arc<dyn DaemonReplacing>>,
    development: bool,
    /// Read once: the traild this client starts does not change under a running client.
    expected_build_identity: OnceLock<Option<String>>,
}

impl DaemonLifecycle {
    pub fn new(configuration: TrailClientConfiguration) -> Self {
        Self::with_dependencies(
            configuration,
            ContinuousRuntimeClock::shared(),
            Arc::new(SystemProcessIdentityReader),
            Arc::new(SystemDaemonProcessLauncher),
            Arc::new(SystemDaemonHealthChecker),
            Some(Arc::new(SystemDaemonReplacer)),
            cfg!(debug_assertions),
        )
    }

    /// `replacer` `None` keeps whatever daemon is registered, whichever build it is.
    pub fn with_dependencies(
        configuration: TrailClientConfiguration,
        clock: SharedClock,
        identity_reader: Arc<dyn ProcessIdentityReading>,
        process_launcher: Arc<dyn DaemonProcessLaunching>,
        health_checker: Arc<dyn DaemonHealthChecking>,
        replacer: Option<Arc<dyn DaemonReplacing>>,
        development: bool,
    ) -> Self {
        let store = DaemonStateStore::new(TrailPaths::new(&configuration.data_directory));
        Self {
            configuration,
            store,
            clock,
            identity_reader,
            process_launcher,
            health_checker,
            replacer,
            development,
            expected_build_identity: OnceLock::new(),
        }
    }

    fn configured_executable(&self) -> Option<&Path> {
        self.configuration.daemon_executable.as_deref()
    }

    async fn ensure_while_holding(
        &self,
        lock: &StartupLock,
        deadline: Deadline,
        budget: &mut AuthenticationRotationBudget,
    ) -> TrailClientResult<LoadedDaemonState> {
        let mut launched_process = false;
        let mut replaced_daemon = false;
        loop {
            let step = self.locked_step(lock, deadline, budget, &mut launched_process, &mut replaced_daemon).await;
            match step {
                Ok(Some(state)) => return Ok(state),
                Ok(None) => {}
                Err(error) => {
                    LOG.debug(
                        "Daemon not ready yet.",
                        &[
                            ("error.code", LogValue::public(error.code.as_str())),
                            ("retryable", LogValue::public(error.retryable)),
                            ("message", LogValue::private(&error.message)),
                        ],
                    );
                    if !error.retryable {
                        return Err(error);
                    }
                    self.wait_for_next_attempt(deadline).await?;
                }
            }
        }
    }

    /// One pass under startup.lock: the daemon when it is ready, `None` to look again.
    async fn locked_step(
        &self,
        lock: &StartupLock,
        deadline: Deadline,
        budget: &mut AuthenticationRotationBudget,
        launched_process: &mut bool,
        replaced_daemon: &mut bool,
    ) -> TrailClientResult<Option<LoadedDaemonState>> {
        match self.inspect(deadline, budget, false).await? {
            Inspection::Ready(state) => return Ok(Some(state)),
            Inspection::Blocked(_, error) => return Err(error),
            Inspection::Absent => {
                if *launched_process {
                    self.wait_for_next_attempt(deadline).await?;
                } else {
                    self.require_own_build_on_disk()?;
                    self.launch_daemon(deadline).await?;
                    *launched_process = true;
                }
            }
            // Another build's daemon: retire it, then the next pass finds no registry (it removes its
            // own on the way out) or a stale one, and starts ours.
            Inspection::Foreign(state) => {
                if *replaced_daemon {
                    self.wait_for_next_attempt(deadline).await?;
                    return Ok(None);
                }
                // A rebuild or update replaced our traild on disk while we ran: the daemon there is
                // likely that newer build, and retiring it would only start it again.
                self.require_own_build_on_disk()?;
                self.retire(&state, deadline).await?;
                *replaced_daemon = true;
            }
            Inspection::Stale(registry) => {
                let removed =
                    self.store.remove_stale_state_if_proven(&registry, lock, self.identity_reader.as_ref())?;
                if !removed {
                    self.wait_for_next_attempt(deadline).await?;
                    return Ok(None);
                }
                LOG.notice("Removed the registry of a daemon that is gone.", &[("pid", LogValue::public(registry.pid))]);
                if *launched_process {
                    self.wait_for_next_attempt(deadline).await?;
                } else {
                    self.require_own_build_on_disk()?;
                    self.launch_daemon(deadline).await?;
                    *launched_process = true;
                }
            }
        }
        Ok(None)
    }

    async fn launch_daemon(&self, deadline: Deadline) -> TrailClientResult<()> {
        let remaining = deadline.remaining(&self.clock, "daemon.spawn")?;
        let executable = self.configured_executable().map(|path| path.to_string_lossy().into_owned());
        LOG.notice(
            "Starting the daemon.",
            &[
                ("home", LogValue::private(self.configuration.data_directory.display())),
                ("traild", LogValue::private(executable.as_deref().unwrap_or("beside the client"))),
                ("expected", LogValue::optional_id(self.current_expected_build_identity())),
            ],
        );
        self.process_launcher
            .launch(self.configured_executable(), &self.configuration.data_directory, true, remaining)
            .await?;
        deadline.remaining(&self.clock, "daemon.spawn")?;
        Ok(())
    }

    /// Asks a daemon from another build to shut down and waits for its process to go, terminating it
    /// when it outlives the grace period. Only ever called under startup.lock.
    async fn retire(&self, state: &LoadedDaemonState, deadline: Deadline) -> TrailClientResult<()> {
        let registry = &state.registry;
        LOG.notice(
            "Replacing a daemon from another build.",
            &[
                ("pid", LogValue::public(registry.pid)),
                ("running", LogValue::optional_id(registry.build_identity.as_deref())),
                ("expected", LogValue::optional_id(self.current_expected_build_identity())),
                ("protocol", LogValue::private(registry.protocol_version)),
            ],
        );
        let remaining = deadline.remaining(&self.clock, "daemon.replace")?;
        if let Some(replacer) = &self.replacer
            && let Err(error) = replacer
                .request_shutdown(&state.endpoint, SHUTDOWN_REQUEST_TIMEOUT_NANOSECONDS.min(remaining))
                .await
        {
            LOG.debug(
                "Shutdown request to the daemon being replaced failed; waiting for it anyway.",
                &[("pid", LogValue::public(registry.pid)), ("cause", LogValue::error(&error))],
            );
        }
        let grace_end = self.clock.now().saturating_add(REPLACEMENT_GRACE_NANOSECONDS);
        let mut terminated = false;
        loop {
            match self.identity_reader.evidence(registry.pid, &registry.process_start_identity) {
                IdentityEvidence::MismatchProven => return Ok(()),
                IdentityEvidence::Matching if !terminated && self.clock.now() >= grace_end => {
                    LOG.notice(
                        "The daemon being replaced did not shut down when asked; sending SIGTERM.",
                        &[("pid", LogValue::public(registry.pid))],
                    );
                    if let Some(replacer) = &self.replacer {
                        replacer.terminate(registry.pid);
                    }
                    terminated = true;
                }
                IdentityEvidence::Matching | IdentityEvidence::Indeterminate(_) => {}
            }
            if self.wait_for_next_attempt(deadline).await.is_err() {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    "A daemon from another Trail build is still running and did not stop.",
                )
                .detail("reason", "daemon_replacement_timed_out")
                .detail("pid", registry.pid.to_string()));
            }
        }
    }

    /// The client can only start the traild of its own build. When the file beside it is no longer
    /// that build (rebuilt in place, or the install updated), whatever it would start is another
    /// build, which this client would then retire again: the loop of a stale client fighting a fresh
    /// one. The older side stops instead, for good, and says to restart it.
    fn require_own_build_on_disk(&self) -> TrailClientResult<()> {
        let Some(expected) = self.checked_expected_build_identity()? else { return Ok(()) };
        let on_disk = self
            .replacer
            .as_ref()
            .and_then(|replacer| replacer.expected_build_identity(self.configured_executable()));
        if on_disk.as_deref() == Some(expected) {
            return Ok(());
        }
        let executable = self.configured_executable().map(|path| path.to_string_lossy().into_owned());
        LOG.notice(
            "This client's traild was replaced on disk; not starting or replacing a daemon.",
            &[
                ("expected", LogValue::id(expected)),
                ("onDisk", LogValue::optional_id(on_disk.as_deref())),
                ("traild", LogValue::private(executable.as_deref().unwrap_or("beside the client"))),
            ],
        );
        Err(TrailClientError::new(
            TrailClientErrorCode::DaemonUnavailable,
            "This Trail was rebuilt or updated while it was running. Restart it.",
        )
        .detail("reason", CLIENT_BUILD_REPLACED_REASON))
    }

    fn current_expected_build_identity(&self) -> Option<&str> {
        self.expected_build_identity
            .get_or_init(|| {
                self.replacer
                    .as_ref()
                    .and_then(|replacer| replacer.expected_build_identity(self.configured_executable()))
            })
            .as_deref()
    }

    fn checked_expected_build_identity(&self) -> TrailClientResult<Option<&str>> {
        let expected = self.current_expected_build_identity();
        if expected.is_some() || self.replacer.is_none() || self.development {
            return Ok(expected);
        }
        let path = resolve_daemon_executable(self.configured_executable(), current_executable().as_deref())
            .map_or_else(|| TrailProduct::DAEMON_NAME.to_owned(), |path| path.to_string_lossy().into_owned());
        Err(TrailClientError::new(
            TrailClientErrorCode::DaemonUnavailable,
            format!("Could not read this Trail installation's daemon at {path}."),
        )
        .detail("reason", "own_daemon_unreadable")
        .detail("executable", path))
    }

    async fn inspect(
        &self,
        deadline: Deadline,
        budget: &mut AuthenticationRotationBudget,
        read_only: bool,
    ) -> TrailClientResult<Inspection> {
        match self.inspect_once(deadline, read_only).await {
            // Reloading the registry and credential is the only auth retry. It is safe because an
            // unauthenticated request cannot have admitted the health operation.
            Err(error) if error.code == TrailClientErrorCode::Unauthenticated && budget.consume() => {
                self.inspect_once(deadline, read_only).await
            }
            result => result,
        }
    }

    /// `read_only` (status): reports the daemon even when this installation's own `traild` cannot be
    /// read; only starting or replacing a daemon needs it.
    async fn inspect_once(&self, deadline: Deadline, read_only: bool) -> TrailClientResult<Inspection> {
        deadline.remaining(&self.clock, "daemon.inspect")?;
        let expected = if read_only {
            self.current_expected_build_identity()
        } else {
            self.checked_expected_build_identity()?
        };
        let timing = TrailClientTiming::shared();
        let registry_start = std::time::Instant::now();
        let Some(registry) = self.store.load_registry()? else { return Ok(Inspection::Absent) };
        match self.identity_reader.evidence(registry.pid, &registry.process_start_identity) {
            IdentityEvidence::MismatchProven => return Ok(Inspection::Stale(registry)),
            IdentityEvidence::Indeterminate(reason) => return Err(unverified_identity(reason)),
            IdentityEvidence::Matching => {}
        }
        let state = self.store.load_exactly(&registry)?;
        timing.record_since(phase_name::REGISTRY, registry_start);
        let inspection = self.coexistence(state.clone(), expected);
        // An incompatible daemon need not be able to answer this client's health schema. Its
        // credential, registry and live process identity have already been checked.
        if registry.protocol_version != ProtocolVersion::CURRENT {
            return match inspection {
                Inspection::Foreign(_) | Inspection::Blocked(..) => Ok(inspection),
                // No coexistence verdict (no replacer or no build identity): an incompatible daemon is
                // never used as if it were compatible.
                _ => Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    format!(
                        "The running Trail daemon speaks protocol {}; this Trail speaks {}.",
                        registry.protocol_version,
                        ProtocolVersion::CURRENT
                    ),
                )
                .detail("reason", "protocol_mismatch")),
            };
        }
        let timeout = deadline.remaining(&self.clock, "daemon.health")?;
        let health = timing
            .measure(phase_name::HEALTH, self.health_checker.health(&state.endpoint, timeout))
            .await?;
        deadline.remaining(&self.clock, "daemon.health")?;
        if health.daemon_boot_id != registry.daemon_boot_id {
            return Err(TrailClientError::new(
                TrailClientErrorCode::DaemonUnavailable,
                "The daemon health response does not match the registered daemon.",
            )
            .detail("reason", "daemon_boot_identity_mismatch"));
        }
        Ok(inspection)
    }

    fn coexistence(&self, mut state: LoadedDaemonState, expected: Option<&str>) -> Inspection {
        let (Some(expected), Some(replacer)) = (expected, &self.replacer) else { return Inspection::Ready(state) };
        let registry = &state.registry;
        let client = replacer.client_side(self.configured_executable(), Some(expected));
        let daemon = Side {
            product_version: registry.product_version.clone(),
            protocol_major: registry.protocol_version.major,
            protocol_minor: registry.protocol_version.minor,
            build_identity: registry.build_identity.clone(),
            executable: registry.executable.clone(),
        };
        match DaemonCoexistence::verdict(&client, &daemon, self.development, &ExecutableOnDisk::at) {
            Verdict::Use => Inspection::Ready(state),
            Verdict::UseWithNotice(notice) => {
                state.notice = Some(notice);
                Inspection::Ready(state)
            }
            Verdict::Replace(_) => Inspection::Foreign(state),
            Verdict::BlockedByNewer => {
                let error = newer_daemon_error(&client, &daemon);
                Inspection::Blocked(Box::new(state), error)
            }
        }
    }

    async fn wait_for_next_attempt(&self, deadline: Deadline) -> TrailClientResult<()> {
        let now = self.clock.now();
        let remaining = deadline.remaining(&self.clock, "daemon.ensure")?;
        self.clock.sleep_until(now.saturating_add(POLL_INTERVAL_NANOSECONDS.min(remaining))).await;
        deadline.remaining(&self.clock, "daemon.ensure")?;
        Ok(())
    }

    fn deadline(&self, operation: &str) -> TrailClientResult<Deadline> {
        let timeout = u64::try_from(self.configuration.ensure_timeout.as_nanos()).unwrap_or(u64::MAX);
        if timeout == 0 {
            return Err(expired(operation));
        }
        Ok(Deadline { terminal: self.clock.now().saturating_add(timeout) })
    }

    async fn inspect_status(&self) -> TrailClientResult<DaemonStatus> {
        let deadline = self.deadline("daemon.status")?;
        let mut budget = AuthenticationRotationBudget::default();
        // Read-only: an unreadable own `traild` must not hide whether a daemon runs.
        Ok(match self.inspect(deadline, &mut budget, true).await? {
            Inspection::Absent | Inspection::Stale(_) => DaemonStatus::Stopped,
            Inspection::Ready(state) | Inspection::Foreign(state) => {
                DaemonStatus::Running(running_daemon(&state.registry))
            }
            Inspection::Blocked(state, _) => DaemonStatus::Running(running_daemon(&state.registry)),
        })
    }
}

#[async_trait]
impl TrailClientDaemonLifecycle for DaemonLifecycle {
    /// Read-only daemon inspection. It never creates directories, acquires startup.lock, removes stale
    /// state, or launches a process.
    async fn status(&self) -> DaemonStatus {
        match self.inspect_status().await {
            Ok(status) => status,
            Err(error) => DaemonStatus::Indeterminate(error.code.as_str().to_owned()),
        }
    }

    /// Every wait, health attempt, lock retry and spawn consumes the single deadline from the client
    /// configuration.
    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState> {
        let deadline = self.deadline("daemon.ensure")?;
        let mut budget = AuthenticationRotationBudget::default();
        loop {
            let attempt = async {
                Ok::<_, TrailClientError>(match self.inspect(deadline, &mut budget, false).await? {
                    Inspection::Ready(state) => Some(state),
                    Inspection::Blocked(_, error) => return Err(error),
                    Inspection::Absent | Inspection::Stale(_) | Inspection::Foreign(_) => {
                        match StartupLock::try_acquire(&self.store.paths.startup_lock())? {
                            Some(lock) => Some(self.ensure_while_holding(&lock, deadline, &mut budget).await?),
                            None => {
                                self.wait_for_next_attempt(deadline).await?;
                                None
                            }
                        }
                    }
                })
            };
            match attempt.await {
                Ok(Some(state)) => return Ok(state),
                Ok(None) => {}
                Err(error) if error.retryable => self.wait_for_next_attempt(deadline).await?,
                Err(error) => return Err(error),
            }
        }
    }

    /// A verified endpoint for commands which must not start the daemon (status, stop). A stale
    /// registry is treated as absent but is deliberately left untouched.
    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>> {
        let Some(registry) = self.store.load_registry()? else { return Ok(None) };
        match self.identity_reader.evidence(registry.pid, &registry.process_start_identity) {
            IdentityEvidence::Matching => self.store.load_exactly(&registry).map(Some),
            IdentityEvidence::MismatchProven => Ok(None),
            IdentityEvidence::Indeterminate(reason) => Err(unverified_identity(reason)),
        }
    }
}

enum Inspection {
    Absent,
    Stale(DaemonRegistry),
    Ready(LoadedDaemonState),
    Blocked(Box<LoadedDaemonState>, TrailClientError),
    /// Alive and healthy, but from another traild build than the one this client starts.
    Foreign(LoadedDaemonState),
}

fn unverified_identity(reason: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::DaemonUnavailable,
        "The daemon process identity could not be verified.",
    )
    .retryable(true)
    .detail("reason", reason)
}

fn newer_daemon_error(client: &Side, daemon: &Side) -> TrailClientError {
    let executable = client.executable.as_deref().map(Path::new);
    let channel = TrailInstallationChannel::detect(executable);
    let remedy = channel.update_instruction(executable);
    let version = |side: &Side| side.product_version.as_ref().map_or_else(|| "unknown".to_owned(), ToString::to_string);
    let daemon_version = version(daemon);
    let client_version = version(client);
    let location = daemon.executable.as_ref().map(|path| format!(" at {path}")).unwrap_or_default();
    TrailClientError::new(
        TrailClientErrorCode::DaemonUnavailable,
        format!(
            "A newer Trail ({daemon_version}) is running{location}. This Trail is {client_version}. Update this Trail: {remedy}."
        ),
    )
    .detail("reason", "newer_daemon_running")
    .detail("daemonVersion", daemon_version)
    .detail("daemonExecutable", daemon.executable.clone().unwrap_or_default())
    .detail("clientVersion", client_version)
    .detail("clientChannel", channel.as_str())
    .detail("remedy", remedy)
}

fn running_daemon(registry: &DaemonRegistry) -> RunningDaemon {
    RunningDaemon {
        daemon_boot_id: registry.daemon_boot_id.clone(),
        process_id: registry.pid,
        base_url: registry.base_url.clone(),
        protocol_version: registry.protocol_version,
        product_version: registry.product_version.clone(),
        executable: registry.executable.clone(),
    }
}

pub(crate) fn public_identity(registry: &DaemonRegistry) -> RunningDaemon {
    running_daemon(registry)
}

#[derive(Debug, Clone, Copy)]
struct Deadline {
    terminal: u64,
}

impl Deadline {
    fn remaining(self, clock: &SharedClock, operation: &str) -> TrailClientResult<u64> {
        let now = clock.now();
        if now >= self.terminal {
            return Err(expired(operation));
        }
        Ok(self.terminal - now)
    }
}

fn expired(operation: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::Timeout, "The daemon lifecycle deadline expired.")
        .detail("operation", operation)
}

struct AuthenticationRotationBudget(bool);

impl Default for AuthenticationRotationBudget {
    fn default() -> Self {
        Self(true)
    }
}

impl AuthenticationRotationBudget {
    fn consume(&mut self) -> bool {
        std::mem::take(&mut self.0)
    }
}

