//! Idempotently discovers or starts one independent daemon.

use std::path::Path;
use std::sync::{Arc, OnceLock};

use async_trait::async_trait;
use trail_api::ProtocolVersion;
use trail_base::{ContinuousRuntimeClock, SharedClock};
use trail_host::identity::IdentityEvidence;
use trail_host::paths::{TrailPaths, canonicalize, resolve_data_home, user_home};
use trail_logging::{Area, LogValue, Logger};

use super::dependencies::{
    DaemonHealthChecking, DaemonProcessLaunching, DaemonReplacing, ProcessIdentityReading, SystemDaemonHealthChecker,
    SystemDaemonProcessLauncher, SystemDaemonReplacer, SystemProcessIdentityReader,
};
use super::registry::{DaemonRegistry, DaemonStateStore, LoadedDaemonState};
use super::startup_lock::StartupLock;
use super::{DaemonStatus, RunningDaemon};
use crate::installation::{
    DaemonCoexistence, ExecutableOnDisk, Notice, Side, TrailInstallationChannel, TrailProduct, Verdict,
    current_executable, resolve_daemon_executable,
};
use crate::timing::{TrailClientTiming, phase_name};
use crate::{TrailClientConfiguration, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "daemon-lifecycle");

const POLL_INTERVAL_NANOSECONDS: u64 = 50_000_000;
/// Only an isolated development profile can terminate a daemon that outlives this grace period.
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
    isolated_development: bool,
    /// Read once: the traild this client starts does not change under a running client.
    expected_build_identity: OnceLock<Option<String>>,
}

impl DaemonLifecycle {
    pub fn new(configuration: TrailClientConfiguration) -> Self {
        let isolated_development = cfg!(debug_assertions)
            && user_home().is_some_and(|home| {
                let environment = |name: &str| std::env::var_os(name).map(|value| value.to_string_lossy().into_owned());
                is_development_profile(&configuration, &environment, &home)
            });
        Self::with_dependencies(
            configuration,
            ContinuousRuntimeClock::shared(),
            Arc::new(SystemProcessIdentityReader),
            Arc::new(SystemDaemonProcessLauncher),
            Arc::new(SystemDaemonHealthChecker),
            Some(Arc::new(SystemDaemonReplacer)),
            isolated_development,
        )
    }

    /// `replacer` `None` keeps whatever daemon is registered, whichever build it is.
    /// The injected isolation decision is also used by the daemon for its private provider process.
    pub fn with_dependencies(
        configuration: TrailClientConfiguration,
        clock: SharedClock,
        identity_reader: Arc<dyn ProcessIdentityReading>,
        process_launcher: Arc<dyn DaemonProcessLaunching>,
        health_checker: Arc<dyn DaemonHealthChecking>,
        replacer: Option<Arc<dyn DaemonReplacing>>,
        isolated_development: bool,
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
            isolated_development,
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
            Inspection::Foreign(mut state) => {
                if *replaced_daemon {
                    self.wait_for_next_attempt(deadline).await?;
                    return Ok(None);
                }
                // A rebuild or update replaced our traild on disk while we ran: the daemon there is
                // likely that newer build, and retiring it would only start it again.
                self.require_own_build_on_disk()?;
                match self.retire(&state, deadline).await? {
                    Retirement::Stopped => *replaced_daemon = true,
                    Retirement::BusyCompatible => {
                        state.notice = Some(Notice::DaemonBusy);
                        return Ok(Some(state));
                    }
                }
            }
            Inspection::Stale(registry) => {
                let removed =
                    self.store.remove_stale_state_if_proven(&registry, lock, self.identity_reader.as_ref())?;
                if !removed {
                    self.wait_for_next_attempt(deadline).await?;
                    return Ok(None);
                }
                LOG.notice(
                    "Removed the registry of a daemon that is gone.",
                    &[("pid", LogValue::public(registry.pid))],
                );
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

    /// Under startup.lock, wait for proof the registered process has exited before starting another.
    async fn retire(&self, state: &LoadedDaemonState, deadline: Deadline) -> TrailClientResult<Retirement> {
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
        let timeout = deadline.remaining(&self.clock, "daemon.replace")?.min(SHUTDOWN_REQUEST_TIMEOUT_NANOSECONDS);
        let replacer = self.replacer.as_ref().ok_or_else(|| {
            TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "Daemon replacement is unavailable.")
        })?;
        // Check the live directories under the startup lock. A symlink can turn a build's
        // default profile into a shared one after this client was created.
        let may_force = self.isolated_development && direct_profile_runtime(&self.store.paths);
        if may_force {
            if let Err(error) = replacer.request_shutdown(&state.endpoint, timeout).await {
                LOG.debug(
                    "The development daemon shutdown request failed. Waiting for the process to exit.",
                    &[("pid", LogValue::public(registry.pid)), ("cause", LogValue::error(&error))],
                );
            }
        } else if let Err(error) = replacer.request_retirement(&state.endpoint, timeout).await {
            LOG.debug(
                "The daemon did not accept conditional retirement.",
                &[("pid", LogValue::public(registry.pid)), ("cause", LogValue::error(&error))],
            );
            if error.code == TrailClientErrorCode::Cancelled {
                return Err(error);
            }
            if error.code == TrailClientErrorCode::DaemonUnavailable
                && error.detail_value("reason") == Some("daemon_busy")
            {
                // Only this protocol went through the health and boot identity checks in inspect_once.
                if registry.protocol_version == ProtocolVersion::CURRENT {
                    deadline.remaining(&self.clock, "daemon.replace")?;
                    return Ok(Retirement::BusyCompatible);
                }
                return Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    "The running Trail daemon is busy and uses a different protocol. Wait for its work to finish and try again.",
                )
                .detail("reason", "daemon_busy")
                .correlation_id(error.correlation_id));
            }
            return Err(TrailClientError::new(
                TrailClientErrorCode::DaemonUnavailable,
                "Trail could not safely replace the running daemon. When its work is finished, run `trail daemon stop` and try again.",
            )
            .detail("reason", "daemon_replacement_deferred")
            .detail("remedy", "trail daemon stop")
            .cause(error.code)
            .correlation_id(error.correlation_id));
        }
        let grace_end = self.clock.now().saturating_add(REPLACEMENT_GRACE_NANOSECONDS);
        let mut terminated = false;
        loop {
            match self.identity_reader.evidence(registry.pid, &registry.process_start_identity) {
                IdentityEvidence::MismatchProven => return Ok(Retirement::Stopped),
                IdentityEvidence::Matching if may_force && !terminated && self.clock.now() >= grace_end => {
                    LOG.notice(
                        "The daemon being replaced did not shut down when asked; sending SIGTERM.",
                        &[("pid", LogValue::public(registry.pid))],
                    );
                    replacer.terminate(registry.pid);
                    terminated = true;
                }
                IdentityEvidence::Matching | IdentityEvidence::Indeterminate(_) => {}
            }
            if self.wait_for_next_attempt(deadline).await.is_err() {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    "The running Trail daemon did not stop in time. Wait for it to exit and try again.",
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
        let on_disk =
            self.replacer.as_ref().and_then(|replacer| replacer.expected_build_identity(self.configured_executable()));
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
        if expected.is_some() || self.replacer.is_none() || self.isolated_development {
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
        let expected =
            if read_only { self.current_expected_build_identity() } else { self.checked_expected_build_identity()? };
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
        let health = timing.measure(phase_name::HEALTH, self.health_checker.health(&state.endpoint, timeout)).await?;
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
        match DaemonCoexistence::verdict(&client, &daemon, self.isolated_development, &ExecutableOnDisk::at) {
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

/// The exact profile keyed by the traild this build starts. A configured home may be shared,
/// even when it happens to point to the same folder as the default.
fn is_development_profile(
    configuration: &TrailClientConfiguration,
    environment: &dyn Fn(&str) -> Option<String>,
    home: &Path,
) -> bool {
    if environment(TrailProduct::HOME_ENVIRONMENT_KEY).is_some() || !home.is_absolute() {
        return false;
    }
    let Some(daemon) =
        resolve_daemon_executable(configuration.daemon_executable.as_deref(), current_executable().as_deref())
    else {
        return false;
    };
    configuration.data_directory == resolve_data_home(environment, home, Some(&daemon), true)
}

/// Allow aliases of the user's home, but never of the development folder, build key or runtime.
fn direct_profile_runtime(paths: &TrailPaths) -> bool {
    let Some(base) = paths.data_home.parent().and_then(Path::parent) else { return false };
    let runtime = paths.runtime();
    let Ok(suffix) = runtime.strip_prefix(base) else { return false };
    match (canonicalize(base), canonicalize(&runtime)) {
        (Ok(base), Ok(actual)) => actual == base.join(suffix),
        (Err(error), _) | (_, Err(error)) => {
            LOG.debug("Could not verify the daemon profile's isolation.", &[("cause", LogValue::error(&error))]);
            false
        }
    }
}

enum Retirement {
    Stopped,
    BusyCompatible,
}

enum Inspection {
    Absent,
    Stale(DaemonRegistry),
    Ready(LoadedDaemonState),
    Blocked(Box<LoadedDaemonState>, TrailClientError),
    /// Another live build. Only a compatible protocol has passed the health check.
    Foreign(LoadedDaemonState),
}

fn unverified_identity(reason: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "The daemon process identity could not be verified.")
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_implicit_profile_of_this_daemon_is_isolated() {
        let folder = tempfile::tempdir().unwrap();
        let home = folder.path();
        let daemon = home.join("build").join("traild");
        let empty = |_: &str| None;
        let profile = resolve_data_home(&empty, home, Some(&daemon), true);
        let configured = |path: &Path| TrailClientConfiguration::new(path, Some(daemon.clone()));
        assert!(is_development_profile(&configured(&profile), &empty, home));

        let explicit =
            |key: &str| (key == TrailProduct::HOME_ENVIRONMENT_KEY).then(|| profile.to_string_lossy().into_owned());
        assert!(!is_development_profile(&configured(&profile), &explicit, home));
        let release = resolve_data_home(&empty, home, Some(&daemon), false);
        assert!(!is_development_profile(&configured(&release), &empty, home));
        let other = resolve_data_home(&empty, home, Some(&home.join("other").join("traild")), true);
        assert!(!is_development_profile(&configured(&other), &empty, home));
        assert!(!DaemonLifecycle::new(configured(home)).isolated_development);
    }
}
