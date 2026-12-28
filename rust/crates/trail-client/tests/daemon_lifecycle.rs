//! Discovering, starting and replacing the daemon, over a temporary data folder, a fake clock and
//! fakes for the process identity, the launcher, the health check and the replacer.

use std::collections::HashMap;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api::{HealthResponse, ProtocolVersion};
use trail_base::testing::FakeRuntimeClock;
use trail_client::installation::{Notice, Side, TrailProductVersion, build_identity_of};
use trail_client::lifecycle::{
    DaemonHealthChecking, DaemonLifecycle, DaemonProcessLaunching, DaemonRegistry, DaemonReplacing, DaemonStateStore,
    ProcessIdentityReading, StartupLock, TrailClientDaemonLifecycle,
};
use trail_client::{
    DaemonEndpoint, DaemonStatus, TrailClientConfiguration, TrailClientError, TrailClientErrorCode as Code,
    TrailClientResult,
};
use trail_host::identity::IdentityEvidence;
use trail_host::paths::TrailPaths;
use trail_host::secure_fs;

const BOOT: &str = "daemon-ready";

struct Root {
    _folder: tempfile::TempDir,
    path: PathBuf,
}

impl Root {
    fn new() -> Self {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().canonicalize().unwrap();
        Self { _folder: folder, path }
    }

    fn paths(&self) -> TrailPaths {
        TrailPaths::new(&self.path)
    }

    fn store(&self) -> DaemonStateStore {
        DaemonStateStore::new(self.paths())
    }

    fn write(&self, registry: &Value) {
        write_state(&self.path, registry, &"a".repeat(64));
    }

    fn token(&self, registry: &Value) -> PathBuf {
        self.paths().runtime().join(registry["tokenRelativePath"].as_str().unwrap())
    }
}

fn write_state(root: &Path, registry: &Value, token: &str) {
    let paths = TrailPaths::new(root);
    secure_fs::create_private_directory(&paths.runtime()).unwrap();
    secure_fs::create_private_directory(&paths.credentials()).unwrap();
    let relative = registry["tokenRelativePath"].as_str().unwrap();
    let token_path = paths.runtime().join(relative);
    std::fs::create_dir_all(token_path.parent().unwrap()).unwrap();
    secure_fs::write_private_file(&token_path, token.as_bytes()).unwrap();
    secure_fs::write_private_file(&paths.registry(), &serde_json::to_vec(registry).unwrap()).unwrap();
}

fn registry(pid: i32, boot: &str) -> Value {
    json!({
        "schemaVersion": 1,
        "protocolVersion": ProtocolVersion::CURRENT,
        "pid": pid,
        "processStartIdentity": format!("darwin:{pid}:100:1"),
        "daemonBootId": boot,
        "baseUrl": "http://127.0.0.1:43179",
        "canonicalHost": "127.0.0.1:43179",
        "tokenRelativePath": format!("credentials/{boot}.token"),
        "createdAt": "2026-08-07T12:00:00Z",
        "readyAt": "2026-08-07T12:00:01Z",
    })
}

fn with(mut value: Value, key: &str, field: impl Into<Value>) -> Value {
    value[key] = field.into();
    value
}

fn built(pid: i32, boot: &str, identity: &str) -> Value {
    with(registry(pid, boot), "buildIdentity", identity)
}

fn pid_of(registry: &Value) -> i32 {
    i32::try_from(registry["pid"].as_i64().unwrap()).unwrap()
}

fn parsed(registry: &Value) -> DaemonRegistry {
    serde_json::from_value(registry.clone()).unwrap()
}

fn health(boot: &str) -> HealthResponse {
    serde_json::from_value(json!({
        "status": "ready",
        "daemonBootId": boot,
        "adapters": [],
        "metadata": { "protocolVersion": ProtocolVersion::CURRENT, "correlationId": "corr-health" },
    }))
    .unwrap()
}

type Identity = Box<dyn Fn(i32) -> IdentityEvidence + Send + Sync>;

struct FakeIdentity {
    answer: Identity,
    lookups: Mutex<HashMap<i32, usize>>,
}

impl FakeIdentity {
    fn new(answer: impl Fn(i32) -> IdentityEvidence + Send + Sync + 'static) -> Arc<Self> {
        Arc::new(Self { answer: Box::new(answer), lookups: Mutex::default() })
    }

    fn matching() -> Arc<Self> {
        Self::new(|_| IdentityEvidence::Matching)
    }

    fn lookups(&self, pid: i32) -> usize {
        self.lookups.lock().unwrap().get(&pid).copied().unwrap_or(0)
    }
}

impl ProcessIdentityReading for FakeIdentity {
    fn evidence(&self, process_id: i32, _expected: &str) -> IdentityEvidence {
        *self.lookups.lock().unwrap().entry(process_id).or_default() += 1;
        (self.answer)(process_id)
    }
}

#[derive(Debug, Clone)]
struct Launch {
    executable: Option<PathBuf>,
    data_directory: PathBuf,
    managed: bool,
}

#[derive(Default)]
struct FakeLauncher {
    publish: Option<(PathBuf, Value)>,
    calls: Mutex<Vec<Launch>>,
}

impl FakeLauncher {
    fn idle() -> Arc<Self> {
        Arc::default()
    }

    /// A launched daemon publishes `registry`.
    fn publishing(root: &Root, registry: &Value) -> Arc<Self> {
        Arc::new(Self { publish: Some((root.path.clone(), registry.clone())), calls: Mutex::default() })
    }

    fn count(&self) -> usize {
        self.calls.lock().unwrap().len()
    }
}

#[async_trait]
impl DaemonProcessLaunching for FakeLauncher {
    async fn launch(
        &self,
        configured_executable: Option<&Path>,
        data_directory: &Path,
        managed_by_client: bool,
        _timeout_nanoseconds: u64,
    ) -> TrailClientResult<()> {
        self.calls.lock().unwrap().push(Launch {
            executable: configured_executable.map(Path::to_path_buf),
            data_directory: data_directory.to_path_buf(),
            managed: managed_by_client,
        });
        if let Some((root, registry)) = &self.publish {
            write_state(root, registry, &"a".repeat(64));
        }
        Ok(())
    }
}

type Health = Box<dyn Fn(&DaemonEndpoint, u64, usize) -> TrailClientResult<HealthResponse> + Send + Sync>;

struct FakeHealth {
    answer: Health,
    calls: Mutex<usize>,
}

impl FakeHealth {
    fn new(
        answer: impl Fn(&DaemonEndpoint, u64, usize) -> TrailClientResult<HealthResponse> + Send + Sync + 'static,
    ) -> Arc<Self> {
        Arc::new(Self { answer: Box::new(answer), calls: Mutex::new(0) })
    }

    /// Answers with the boot of whichever daemon is asked.
    fn ready() -> Arc<Self> {
        Self::new(|endpoint, _, _| Ok(health(&endpoint.daemon_boot_id)))
    }

    fn count(&self) -> usize {
        *self.calls.lock().unwrap()
    }
}

#[async_trait]
impl DaemonHealthChecking for FakeHealth {
    async fn health(&self, endpoint: &DaemonEndpoint, timeout: u64) -> TrailClientResult<HealthResponse> {
        let call = {
            let mut calls = self.calls.lock().unwrap();
            *calls += 1;
            *calls
        };
        (self.answer)(endpoint, timeout, call)
    }
}

#[derive(Default)]
struct FakeReplacer {
    /// The traild on disk reads as each of these in turn, then stays at the last one.
    on_disk: Mutex<Vec<Option<String>>>,
    client: Option<Side>,
    on_shutdown: Option<Box<dyn Fn() + Send + Sync>>,
    requests: Mutex<usize>,
    retirements: Mutex<Vec<ProtocolVersion>>,
    retirement_error: Option<TrailClientError>,
    terminated: Mutex<Vec<i32>>,
}

impl FakeReplacer {
    fn reading(on_disk: &[Option<&str>]) -> Self {
        Self {
            on_disk: Mutex::new(on_disk.iter().map(|identity| identity.map(str::to_owned)).collect()),
            ..Self::default()
        }
    }

    fn expecting(identity: Option<&str>) -> Self {
        Self::reading(&[identity])
    }

    fn requests(&self) -> usize {
        *self.requests.lock().unwrap()
    }

    fn retirements(&self) -> Vec<ProtocolVersion> {
        self.retirements.lock().unwrap().clone()
    }

    fn terminated(&self) -> Vec<i32> {
        self.terminated.lock().unwrap().clone()
    }
}

#[async_trait]
impl DaemonReplacing for FakeReplacer {
    fn expected_build_identity(&self, _configured: Option<&Path>) -> Option<String> {
        let mut reads = self.on_disk.lock().unwrap();
        if reads.len() > 1 { reads.remove(0) } else { reads[0].clone() }
    }

    fn client_side(&self, configured: Option<&Path>, build_identity: Option<&str>) -> Side {
        self.client.clone().unwrap_or_else(|| Side {
            product_version: Some(TrailProductVersion::current()),
            protocol_major: ProtocolVersion::CURRENT.major,
            protocol_minor: ProtocolVersion::CURRENT.minor,
            build_identity: build_identity.map(str::to_owned),
            executable: configured.map(|path| path.to_string_lossy().into_owned()),
        })
    }

    async fn request_shutdown(&self, _endpoint: &DaemonEndpoint, _timeout: u64) -> TrailClientResult<()> {
        *self.requests.lock().unwrap() += 1;
        if let Some(shutdown) = &self.on_shutdown {
            shutdown();
        }
        Ok(())
    }

    async fn request_retirement(&self, endpoint: &DaemonEndpoint, _timeout: u64) -> TrailClientResult<()> {
        self.retirements.lock().unwrap().push(endpoint.protocol_version);
        if let Some(error) = &self.retirement_error {
            return Err(error.clone());
        }
        if let Some(shutdown) = &self.on_shutdown {
            shutdown();
        }
        Ok(())
    }

    fn terminate(&self, process_id: i32) {
        self.terminated.lock().unwrap().push(process_id);
    }
}

struct Setup {
    executable: Option<PathBuf>,
    timeout: Duration,
    clock: Arc<FakeRuntimeClock>,
    identity: Arc<FakeIdentity>,
    launcher: Arc<FakeLauncher>,
    health: Arc<FakeHealth>,
    replacer: Option<Arc<FakeReplacer>>,
    development: bool,
}

impl Default for Setup {
    fn default() -> Self {
        Self {
            executable: None,
            timeout: Duration::from_secs(1),
            clock: Arc::new(FakeRuntimeClock::new(0)),
            identity: FakeIdentity::matching(),
            launcher: FakeLauncher::idle(),
            health: FakeHealth::ready(),
            replacer: None,
            development: true,
        }
    }
}

struct Lifecycle {
    inner: DaemonLifecycle,
    clock: Arc<FakeRuntimeClock>,
}

impl Setup {
    fn build(self, root: &Root) -> Lifecycle {
        let mut configuration = TrailClientConfiguration::new(&root.path, self.executable);
        configuration.ensure_timeout = self.timeout;
        let replacer = self.replacer.map(|replacer| replacer as Arc<dyn DaemonReplacing>);
        let inner = DaemonLifecycle::with_dependencies(
            configuration,
            self.clock.clone(),
            self.identity,
            self.launcher,
            self.health,
            replacer,
            self.development,
        );
        Lifecycle { inner, clock: self.clock }
    }
}

/// Runs `operation`, moving the clock past every poll it parks on.
async fn drive<T>(clock: &FakeRuntimeClock, operation: impl Future<Output = T>) -> T {
    let time = async {
        loop {
            clock.wait_for_pending_sleeps(1).await;
            clock.advance_by(50_000_000);
        }
    };
    tokio::select! {
        biased;
        value = operation => value,
        () = time => unreachable!("the clock never stops"),
    }
}

impl Lifecycle {
    async fn ensure(&self) -> TrailClientResult<trail_client::lifecycle::LoadedDaemonState> {
        drive(&self.clock, self.inner.ensure()).await
    }

    async fn error(&self) -> TrailClientError {
        self.ensure().await.expect_err("ensure should fail")
    }
}

fn has(error: &TrailClientError, key: &str, value: &str) -> bool {
    error.detail_value(key) == Some(value)
}

#[tokio::test]
async fn status_reads_old_and_new_registries_without_locking_or_spawning() {
    for with_installation in [false, true] {
        let root = Root::new();
        let mut current = registry(42, BOOT);
        if with_installation {
            current["productVersion"] = TrailProductVersion::current().as_str().into();
            current["executable"] = "/opt/trail/traild".into();
        }
        root.write(&current);
        let launcher = FakeLauncher::idle();
        let health = FakeHealth::ready();
        let lifecycle = Setup { launcher: launcher.clone(), health: health.clone(), ..Setup::default() }.build(&root);

        let DaemonStatus::Running(running) = lifecycle.inner.status().await else { panic!("expected running") };
        assert_eq!(running.daemon_boot_id, BOOT);
        assert_eq!(running.process_id, 42);
        assert_eq!(running.product_version, parsed(&current).product_version);
        assert_eq!(running.executable, parsed(&current).executable);
        assert_eq!(launcher.count(), 0);
        assert_eq!(health.count(), 1);
        assert!(!root.paths().startup_lock().exists());
    }
}

#[tokio::test]
async fn status_reports_stale_state_as_stopped_without_deleting_it() {
    let root = Root::new();
    let stale = registry(42, "daemon-stale");
    root.write(&stale);
    let launcher = FakeLauncher::idle();
    let health = FakeHealth::ready();
    let identity = FakeIdentity::new(|_| IdentityEvidence::MismatchProven);
    let lifecycle =
        Setup { launcher: launcher.clone(), health: health.clone(), identity, ..Setup::default() }.build(&root);

    assert_eq!(lifecycle.inner.status().await, DaemonStatus::Stopped);
    assert!(root.paths().registry().exists());
    assert!(root.token(&stale).exists());
    assert_eq!(launcher.count(), 0);
    assert_eq!(health.count(), 0);
}

#[tokio::test]
async fn ensure_reuses_an_authenticated_healthy_daemon() {
    let root = Root::new();
    let existing = registry(42, "daemon-existing");
    root.write(&existing);
    let launcher = FakeLauncher::idle();
    let health = FakeHealth::ready();
    let lifecycle = Setup { launcher: launcher.clone(), health: health.clone(), ..Setup::default() }.build(&root);

    let state = lifecycle.ensure().await.unwrap();

    assert_eq!(state.registry, parsed(&existing));
    assert_eq!(state.endpoint.daemon_boot_id, "daemon-existing");
    assert_eq!(launcher.count(), 0);
    assert_eq!(health.count(), 1);
}

#[tokio::test]
async fn ensure_starts_one_daemon_under_the_startup_lock() {
    let root = Root::new();
    let executable = root.path.join("bin/traild");
    let spawned = registry(43, "daemon-spawned");
    let launcher = FakeLauncher::publishing(&root, &spawned);
    let health = FakeHealth::ready();
    let identity =
        FakeIdentity::new(|pid| if pid == 43 { IdentityEvidence::Matching } else { IdentityEvidence::MismatchProven });
    let lifecycle = Setup {
        executable: Some(executable.clone()),
        launcher: launcher.clone(),
        health: health.clone(),
        identity,
        ..Setup::default()
    }
    .build(&root);

    let state = lifecycle.ensure().await.unwrap();

    assert_eq!(state.registry, parsed(&spawned));
    assert_eq!(launcher.count(), 1);
    let call = launcher.calls.lock().unwrap()[0].clone();
    assert_eq!(call.executable, Some(executable));
    assert_eq!(call.data_directory, root.path);
    assert!(call.managed);
    assert_eq!(health.count(), 1);
    assert!(StartupLock::try_acquire(&root.paths().startup_lock()).unwrap().is_some());
}

#[tokio::test]
async fn stale_cleanup_needs_repeated_mismatch_proof_before_one_spawn() {
    let root = Root::new();
    let stale = registry(42, "daemon-stale");
    let replacement = registry(43, "daemon-replacement");
    root.write(&stale);
    let launcher = FakeLauncher::publishing(&root, &replacement);
    let identity =
        FakeIdentity::new(|pid| if pid == 42 { IdentityEvidence::MismatchProven } else { IdentityEvidence::Matching });
    let lifecycle = Setup { launcher: launcher.clone(), identity: identity.clone(), ..Setup::default() }.build(&root);

    let state = lifecycle.ensure().await.unwrap();

    assert_eq!(state.registry, parsed(&replacement));
    assert!(!root.token(&stale).exists());
    assert!(root.token(&replacement).exists());
    assert_eq!(launcher.count(), 1);
    assert!(identity.lookups(42) >= 3);
}

#[tokio::test]
async fn matching_or_indeterminate_identity_never_permits_cleanup_or_spawn() {
    let root = Root::new();
    let unproven = registry(42, "daemon-unproven");
    root.write(&unproven);
    let launcher = FakeLauncher::idle();
    for evidence in [IdentityEvidence::Matching, IdentityEvidence::Indeterminate("permission_denied")] {
        let health = FakeHealth::new(|_, _, _| {
            Err(TrailClientError::new(Code::DaemonUnavailable, "Health is temporarily unavailable.").retryable(true))
        });
        let identity = FakeIdentity::new(move |_| evidence.clone());
        let lifecycle = Setup {
            timeout: Duration::from_millis(100),
            launcher: launcher.clone(),
            health,
            identity,
            ..Setup::default()
        }
        .build(&root);

        assert_eq!(lifecycle.error().await.code, Code::Timeout);
        assert_eq!(launcher.count(), 0);
        assert!(root.paths().registry().exists());
        assert!(root.token(&unproven).exists());
    }
}

#[tokio::test]
async fn authentication_rotates_once_and_never_loops() {
    for succeeds in [true, false] {
        let root = Root::new();
        let current = registry(42, "daemon-auth");
        root.write(&current);
        let health = FakeHealth::new(move |_, _, call| {
            if call == 1 || !succeeds {
                return Err(TrailClientError::new(Code::Unauthenticated, "The daemon credential was rejected."));
            }
            Ok(health("daemon-auth"))
        });
        let lifecycle = Setup { health: health.clone(), ..Setup::default() }.build(&root);

        match lifecycle.ensure().await {
            Ok(state) => {
                assert!(succeeds);
                assert_eq!(state.registry, parsed(&current));
            }
            Err(error) => {
                assert!(!succeeds);
                assert_eq!(error.code, Code::Unauthenticated);
            }
        }
        assert_eq!(health.count(), 2);
    }
}

#[tokio::test]
async fn one_total_deadline_includes_a_late_health_response() {
    let root = Root::new();
    root.write(&registry(42, "daemon-late"));
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let moved = clock.clone();
    let health = FakeHealth::new(move |_, timeout, _| {
        assert_eq!(timeout, 100_000_000);
        moved.advance_by(timeout);
        Ok(health("daemon-late"))
    });
    let lifecycle =
        Setup { timeout: Duration::from_millis(100), clock, health: health.clone(), ..Setup::default() }.build(&root);

    assert_eq!(lifecycle.error().await.code, Code::Timeout);
    assert_eq!(health.count(), 1);
}

#[tokio::test]
async fn startup_lock_contention_is_bounded_and_never_bypassed() {
    let root = Root::new();
    let competing = StartupLock::try_acquire(&root.paths().startup_lock()).unwrap().expect("free lock");
    let launcher = FakeLauncher::idle();
    let lifecycle =
        Setup { timeout: Duration::from_millis(100), launcher: launcher.clone(), ..Setup::default() }.build(&root);

    assert_eq!(lifecycle.error().await.code, Code::Timeout);
    assert_eq!(launcher.count(), 0);
    drop(competing);
}

#[tokio::test]
async fn existing_endpoint_verifies_identity_but_never_probes_or_starts() {
    let root = Root::new();
    let existing = registry(42, "daemon-existing");
    root.write(&existing);
    let launcher = FakeLauncher::idle();
    let health = FakeHealth::ready();
    let matching = Setup { launcher: launcher.clone(), health: health.clone(), ..Setup::default() }.build(&root);

    let state = matching.inner.existing_endpoint().await.unwrap().unwrap();
    assert_eq!(state.registry, parsed(&existing));
    assert_eq!(launcher.count(), 0);
    assert_eq!(health.count(), 0);

    let identity = FakeIdentity::new(|_| IdentityEvidence::MismatchProven);
    let stale = Setup { identity, ..Setup::default() }.build(&root);
    assert_eq!(stale.inner.existing_endpoint().await.unwrap(), None);
    assert!(root.paths().registry().exists());
}

#[test]
fn registry_parsing_enforces_the_canonical_token_path_and_process_identity() {
    let root = Root::new();
    let invalid = with(
        with(registry(42, "daemon-invalid"), "processStartIdentity", "darwin:43:100:1"),
        "tokenRelativePath",
        "credentials/nested/daemon-invalid.token",
    );
    root.write(&invalid);
    assert!(root.store().load_registry().is_err());
}

#[test]
fn a_loaded_endpoint_carries_the_registered_protocol() {
    let root = Root::new();
    let future = ProtocolVersion { major: ProtocolVersion::CURRENT.major, minor: ProtocolVersion::CURRENT.minor + 1 };
    let registered = with(registry(43, "daemon-future"), "protocolVersion", json!(future));
    root.write(&registered);
    let state = root.store().load_exactly(&parsed(&registered)).unwrap();
    assert_eq!(state.endpoint.protocol_version, future);
}

#[test]
fn registry_parsing_rejects_noncanonical_process_identities() {
    for identity in ["darwin:042:100:1", "darwin:42:0100:1", "darwin:42:100:1000000", "linux:042:100", "linux:42:0100"]
    {
        let root = Root::new();
        root.write(&with(registry(42, "daemon-invalid-identity"), "processStartIdentity", identity));
        assert!(root.store().load_registry().is_err(), "{identity}");
    }
}

#[test]
fn a_credential_must_be_the_exact_lowercase_hex_encoding() {
    let invalid = ["a".repeat(63), "a".repeat(65), "A".repeat(64), "g".repeat(64), format!("{}\n", "a".repeat(64))];
    for token in invalid {
        let root = Root::new();
        let current = registry(42, "daemon-token");
        write_state(&root.path, &current, &token);
        assert!(root.store().load_exactly(&parsed(&current)).is_err(), "{token:?}");
    }
}

#[tokio::test]
async fn a_daemon_from_this_same_build_is_reused() {
    let root = Root::new();
    let current = built(60, "daemon-same", "uuid:aa");
    root.write(&current);
    let launcher = FakeLauncher::idle();
    let replacer = Arc::new(FakeReplacer::expecting(Some("uuid:aa")));
    let lifecycle =
        Setup { launcher: launcher.clone(), replacer: Some(replacer.clone()), ..Setup::default() }.build(&root);

    assert_eq!(lifecycle.ensure().await.unwrap().registry, parsed(&current));
    assert_eq!(launcher.count(), 0);
    assert_eq!(replacer.requests(), 0);
}

/// A replacer whose shutdown request makes the old daemon remove its registry and go.
fn obedient(root: &Root, mut replacer: FakeReplacer) -> (Arc<FakeReplacer>, Arc<Mutex<bool>>) {
    let gone = Arc::new(Mutex::new(false));
    let (flag, path) = (gone.clone(), root.paths().registry());
    replacer.on_shutdown = Some(Box::new(move || {
        *flag.lock().unwrap() = true;
        std::fs::remove_file(&path).unwrap();
    }));
    (Arc::new(replacer), gone)
}

fn replacing(old: &Value, new: &Value, gone: impl Fn() -> bool + Send + Sync + 'static) -> Arc<FakeIdentity> {
    let (old, new) = (pid_of(old), pid_of(new));
    FakeIdentity::new(move |pid| match pid {
        pid if pid == old && !gone() => IdentityEvidence::Matching,
        pid if pid == new => IdentityEvidence::Matching,
        _ => IdentityEvidence::MismatchProven,
    })
}

#[tokio::test]
async fn a_daemon_from_another_build_is_asked_to_stop_and_replaced() {
    for running in [Some("uuid:old"), None] {
        let root = Root::new();
        let mut old = registry(61, "daemon-old");
        if let Some(identity) = running {
            old["buildIdentity"] = identity.into();
        }
        let new = built(62, "daemon-new", "uuid:ours");
        root.write(&old);
        let (replacer, gone) = obedient(&root, FakeReplacer::expecting(Some("uuid:ours")));
        let launcher = FakeLauncher::publishing(&root, &new);
        let identity = replacing(&old, &new, move || *gone.lock().unwrap());
        let lifecycle =
            Setup { launcher: launcher.clone(), identity, replacer: Some(replacer.clone()), ..Setup::default() }
                .build(&root);

        assert_eq!(lifecycle.ensure().await.unwrap().registry, parsed(&new));
        assert_eq!(replacer.requests(), 1);
        assert!(replacer.retirements().is_empty());
        assert!(replacer.terminated().is_empty());
        assert_eq!(launcher.count(), 1);
    }
}

#[tokio::test]
async fn a_daemon_that_ignores_the_request_is_terminated_after_the_grace_period() {
    let root = Root::new();
    let old = built(63, "daemon-stubborn", "uuid:old");
    let new = built(64, "daemon-new", "uuid:ours");
    root.write(&old);
    let replacer = Arc::new(FakeReplacer::expecting(Some("uuid:ours")));
    let launcher = FakeLauncher::publishing(&root, &new);
    let watched = replacer.clone();
    let identity = replacing(&old, &new, move || watched.terminated().contains(&63));
    let lifecycle = Setup {
        timeout: Duration::from_secs(20),
        launcher: launcher.clone(),
        identity,
        replacer: Some(replacer.clone()),
        ..Setup::default()
    }
    .build(&root);

    assert_eq!(lifecycle.ensure().await.unwrap().registry, parsed(&new));
    assert!(lifecycle.clock.pending_sleeps() == 0);
    assert_eq!(replacer.terminated(), [63]);
    assert_eq!(launcher.count(), 1);
}

#[cfg(unix)]
#[tokio::test]
async fn a_development_profile_redirected_to_a_shared_daemon_never_forces_shutdown() {
    let mut root = Root::new();
    let shared = root.path.join("shared");
    let redirected = root.path.join("profile");
    std::fs::create_dir(&shared).unwrap();
    let old = built(63, "daemon-shared", "uuid:old");
    write_state(&shared, &old, &"a".repeat(64));
    root.path = redirected.clone();
    let replacer =
        Arc::new(FakeReplacer { retirement_error: Some(busy()), ..FakeReplacer::expecting(Some("uuid:ours")) });
    let launcher = FakeLauncher::idle();
    let lifecycle = Setup {
        timeout: Duration::from_secs(20),
        launcher: launcher.clone(),
        replacer: Some(replacer.clone()),
        development: true,
        ..Setup::default()
    }
    .build(&root);
    std::os::unix::fs::symlink(shared, redirected).unwrap();

    let state = lifecycle.ensure().await.unwrap();
    assert_eq!(state.notice, Some(Notice::DaemonBusy));
    assert_eq!(replacer.retirements(), [ProtocolVersion::CURRENT]);
    assert_eq!(replacer.requests(), 0);
    assert!(replacer.terminated().is_empty());
    assert_eq!(launcher.count(), 0);
}

#[tokio::test]
async fn without_a_build_to_expect_the_running_daemon_is_kept() {
    let root = Root::new();
    let kept = built(65, "daemon-kept", "uuid:x");
    root.write(&kept);
    let replacer = Arc::new(FakeReplacer::expecting(None));
    let lifecycle = Setup { replacer: Some(replacer.clone()), ..Setup::default() }.build(&root);

    assert_eq!(lifecycle.ensure().await.unwrap().registry, parsed(&kept));
    assert_eq!(replacer.requests(), 0);
}

#[tokio::test]
async fn a_release_client_reports_the_path_of_its_unreadable_daemon() {
    let root = Root::new();
    let executable = root.path.join("missing-traild");
    let launcher = FakeLauncher::idle();
    let lifecycle = Setup {
        executable: Some(executable.clone()),
        launcher: launcher.clone(),
        replacer: Some(Arc::new(FakeReplacer::expecting(None))),
        development: false,
        ..Setup::default()
    }
    .build(&root);

    let error = lifecycle.error().await;
    assert_eq!(error.code, Code::DaemonUnavailable);
    assert!(has(&error, "reason", "own_daemon_unreadable"));
    assert!(has(&error, "executable", &executable.to_string_lossy()));
    assert_eq!(launcher.count(), 0);
}

#[tokio::test]
async fn status_still_reports_the_daemon_when_the_own_traild_is_unreadable() {
    let root = Root::new();
    let lifecycle = Setup {
        executable: Some(root.path.join("missing-traild")),
        replacer: Some(Arc::new(FakeReplacer::expecting(None))),
        development: false,
        ..Setup::default()
    }
    .build(&root);
    assert_eq!(lifecycle.inner.status().await, DaemonStatus::Stopped);

    root.write(&built(66, "daemon-kept", "uuid:x"));
    assert!(matches!(lifecycle.inner.status().await, DaemonStatus::Running(_)));
}

#[tokio::test]
async fn a_client_rebuilt_on_disk_leaves_the_new_builds_daemon_alone() {
    let root = Root::new();
    let first = built(67, "daemon-ours", "uuid:old");
    root.write(&first);
    let replacer = Arc::new(FakeReplacer::reading(&[Some("uuid:old"), Some("uuid:new")]));
    let launcher = FakeLauncher::idle();
    let lifecycle =
        Setup { launcher: launcher.clone(), replacer: Some(replacer.clone()), ..Setup::default() }.build(&root);
    assert_eq!(lifecycle.ensure().await.unwrap().registry, parsed(&first));

    // A rebuild replaced traild on disk and the new build's client brought its daemon up.
    root.write(&built(68, "daemon-newer", "uuid:new"));
    let error = lifecycle.error().await;

    assert_eq!(error.code, Code::DaemonUnavailable);
    assert!(!error.retryable);
    assert!(has(&error, "reason", "client_build_replaced"));
    assert_eq!(replacer.requests(), 0);
    assert!(replacer.terminated().is_empty());
    assert_eq!(launcher.count(), 0);
}

#[tokio::test]
async fn a_client_rebuilt_on_disk_does_not_start_the_new_build_itself() {
    let root = Root::new();
    let first = built(69, "daemon-ours", "uuid:old");
    root.write(&first);
    let replacer = Arc::new(FakeReplacer::reading(&[Some("uuid:old"), Some("uuid:new")]));
    let launcher = FakeLauncher::idle();
    let lifecycle = Setup { launcher: launcher.clone(), replacer: Some(replacer), ..Setup::default() }.build(&root);
    assert_eq!(lifecycle.ensure().await.unwrap().registry, parsed(&first));

    // The daemon went away and nobody started another yet.
    std::fs::remove_file(root.paths().registry()).unwrap();
    let error = lifecycle.error().await;
    assert!(has(&error, "reason", "client_build_replaced"));
    assert_eq!(launcher.count(), 0);
}

// The coexistence rule in release mode.

fn release_client(minor: u16) -> Side {
    Side {
        product_version: Some(TrailProductVersion::new("1.2.0")),
        protocol_major: ProtocolVersion::CURRENT.major,
        protocol_minor: minor,
        build_identity: Some("uuid:ours".to_owned()),
        executable: Some("/opt/homebrew/Cellar/trail/1.2.0/bin/trail".to_owned()),
    }
}

fn release_replacer(client: Side) -> FakeReplacer {
    FakeReplacer { client: Some(client), ..FakeReplacer::expecting(Some("uuid:ours")) }
}

/// A daemon registered by an executable still on disk as launched, so the version rules decide.
fn running(root: &Root, pid: i32, boot: &str, version: &str) -> Value {
    let path = root.path.join("daemon-traild");
    std::fs::write(&path, "").unwrap();
    let daemon = built(pid, boot, &build_identity_of(&path).unwrap());
    with(with(daemon, "productVersion", version), "executable", path.to_string_lossy().as_ref())
}

#[tokio::test]
async fn a_newer_daemon_with_the_same_protocol_minor_is_used_with_a_notice() {
    let root = Root::new();
    let daemon = running(&root, 80, "daemon-newer", "1.3.0");
    root.write(&daemon);
    let replacer = Arc::new(release_replacer(release_client(ProtocolVersion::CURRENT.minor)));
    let launcher = FakeLauncher::idle();
    let lifecycle =
        Setup { launcher: launcher.clone(), replacer: Some(replacer.clone()), development: false, ..Setup::default() }
            .build(&root);

    let state = lifecycle.ensure().await.unwrap();

    assert_eq!(state.registry, parsed(&daemon));
    assert_eq!(state.notice, Some(Notice::NewerDaemon));
    assert_eq!(replacer.requests(), 0);
    assert!(replacer.retirements().is_empty());
    assert_eq!(launcher.count(), 0);
}

/// The error of a release client that meets `daemon`; nothing is stopped or started.
async fn blocked(root: &Root, daemon: &Value, client: Side) -> TrailClientError {
    root.write(daemon);
    let replacer = Arc::new(release_replacer(client));
    let launcher = FakeLauncher::idle();
    let lifecycle =
        Setup { launcher: launcher.clone(), replacer: Some(replacer.clone()), development: false, ..Setup::default() }
            .build(root);
    let error = lifecycle.error().await;
    assert_eq!(replacer.requests(), 0);
    assert!(replacer.retirements().is_empty());
    assert_eq!(launcher.count(), 0);
    error
}

#[tokio::test]
async fn a_newer_daemon_with_another_protocol_minor_blocks_with_the_channel_remedy() {
    let root = Root::new();
    let daemon = running(&root, 81, "daemon-newer", "1.3.0");
    let error = blocked(&root, &daemon, release_client(ProtocolVersion::CURRENT.minor - 1)).await;

    assert_eq!(error.code, Code::DaemonUnavailable);
    assert!(!error.retryable);
    assert!(has(&error, "reason", "newer_daemon_running"));
    assert!(has(&error, "clientChannel", "homebrew"));
    assert!(has(&error, "remedy", "brew upgrade trail"));
    assert!(error.message.contains("brew upgrade"));
}

#[tokio::test]
async fn a_daemon_with_a_higher_protocol_major_blocks() {
    let root = Root::new();
    let daemon = with(
        running(&root, 82, "daemon-major", "2.0.0"),
        "protocolVersion",
        json!({ "major": ProtocolVersion::CURRENT.major + 2, "minor": 0 }),
    );
    let error = blocked(&root, &daemon, release_client(ProtocolVersion::CURRENT.minor)).await;

    assert!(has(&error, "reason", "newer_daemon_running"));
    assert!(!error.retryable);
}

#[derive(Debug, Clone, Copy)]
enum Outdated {
    Older,
    OlderProtocol,
    Orphan,
    NoProductVersion,
}

#[tokio::test]
async fn an_older_orphaned_or_versionless_daemon_is_replaced() {
    for kind in [Outdated::Older, Outdated::OlderProtocol, Outdated::Orphan, Outdated::NoProductVersion] {
        let root = Root::new();
        let existing = root.path.join("daemon-traild");
        std::fs::write(&existing, "").unwrap();
        let mut old = built(90, "daemon-old", "uuid:theirs");
        match kind {
            Outdated::Older => {
                old["productVersion"] = "1.1.0".into();
                old["executable"] = existing.to_string_lossy().as_ref().into();
            }
            Outdated::OlderProtocol => {
                old["productVersion"] = "1.1.0".into();
                old["protocolVersion"] =
                    json!(ProtocolVersion { minor: ProtocolVersion::CURRENT.minor - 1, ..ProtocolVersion::CURRENT });
            }
            Outdated::Orphan => {
                old["productVersion"] = "9.9.9".into();
                old["executable"] = root.path.join("gone").to_string_lossy().as_ref().into();
            }
            Outdated::NoProductVersion => {}
        }
        let new = built(91, "daemon-new", "uuid:ours");
        root.write(&old);
        let (replacer, gone) = obedient(&root, release_replacer(release_client(ProtocolVersion::CURRENT.minor)));
        let launcher = FakeLauncher::publishing(&root, &new);
        let identity = replacing(&old, &new, move || *gone.lock().unwrap());
        let lifecycle = Setup {
            launcher: launcher.clone(),
            identity,
            replacer: Some(replacer.clone()),
            development: false,
            ..Setup::default()
        }
        .build(&root);

        let state = lifecycle.ensure().await.unwrap();

        assert_eq!(state.registry, parsed(&new), "{kind:?}");
        assert_eq!(state.notice, None);
        assert_eq!(replacer.requests(), 0);
        assert_eq!(replacer.retirements(), [parsed(&old).protocol_version]);
        assert!(replacer.terminated().is_empty());
        assert_eq!(launcher.count(), 1);
    }
}

fn busy() -> TrailClientError {
    TrailClientError::new(Code::DaemonUnavailable, "Busy").retryable(true).detail("reason", "daemon_busy")
}

#[tokio::test]
async fn a_release_keeps_the_busy_compatible_daemon_only_after_health_confirms_its_boot() {
    for matches in [true, false] {
        let root = Root::new();
        let old = running(&root, 90, "daemon-old", "1.1.0");
        root.write(&old);
        let replacer = Arc::new(FakeReplacer {
            retirement_error: Some(busy()),
            ..release_replacer(release_client(ProtocolVersion::CURRENT.minor))
        });
        let launcher = FakeLauncher::idle();
        let health = FakeHealth::new(move |_, _, _| Ok(health(if matches { "daemon-old" } else { "wrong-boot" })));
        let lifecycle = Setup {
            launcher: launcher.clone(),
            health,
            replacer: Some(replacer.clone()),
            development: false,
            ..Setup::default()
        }
        .build(&root);

        if matches {
            let state = lifecycle.ensure().await.unwrap();
            assert_eq!(state.registry, parsed(&old));
            assert_eq!(state.notice, Some(Notice::DaemonBusy));
            assert_eq!(replacer.retirements(), [ProtocolVersion::CURRENT]);
        } else {
            assert!(has(&lifecycle.error().await, "reason", "daemon_boot_identity_mismatch"));
            assert!(replacer.retirements().is_empty());
        }
        assert_eq!(replacer.requests(), 0);
        assert!(replacer.terminated().is_empty());
        assert_eq!(launcher.count(), 0);
    }
}

#[tokio::test]
async fn a_release_never_forces_retirement_or_starts_a_second_daemon() {
    let current = ProtocolVersion::CURRENT;
    let previous = ProtocolVersion { minor: current.minor - 1, ..current };
    for (version, refusal, reason) in [
        (previous, Some(busy()), "daemon_busy"),
        (previous, Some(TrailClientError::new(Code::CapabilityUnavailable, "No route")), "daemon_replacement_deferred"),
        (current, Some(TrailClientError::new(Code::Timeout, "Timeout").retryable(true)), "daemon_replacement_deferred"),
        (
            current,
            Some(TrailClientError::new(Code::Forbidden, "Refused").detail("reason", "daemon_busy")),
            "daemon_replacement_deferred",
        ),
        // The daemon accepted retirement but the registered process still exists past the debug grace period.
        (current, None, "daemon_replacement_timed_out"),
    ] {
        let root = Root::new();
        let old = with(running(&root, 90, "daemon-old", "1.1.0"), "protocolVersion", json!(version));
        root.write(&old);
        let replacer =
            Arc::new(FakeReplacer { retirement_error: refusal, ..release_replacer(release_client(current.minor)) });
        let launcher = FakeLauncher::idle();
        let lifecycle = Setup {
            timeout: Duration::from_secs(20),
            launcher: launcher.clone(),
            replacer: Some(replacer.clone()),
            development: false,
            ..Setup::default()
        }
        .build(&root);

        let error = lifecycle.error().await;
        assert_eq!(error.code, Code::DaemonUnavailable);
        assert!(has(&error, "reason", reason), "{error:?}");
        assert!(!error.retryable);
        if reason == "daemon_replacement_deferred" {
            assert!(error.message.contains("trail daemon stop"));
        }
        assert_eq!(replacer.retirements(), [version]);
        assert_eq!(replacer.requests(), 0);
        assert!(replacer.terminated().is_empty());
        assert_eq!(launcher.count(), 0);
        // A separate, explicit stop still has the registered endpoint and credential.
        assert_eq!(lifecycle.inner.existing_endpoint().await.unwrap().unwrap().registry, parsed(&old));
    }
}

#[tokio::test]
async fn status_reports_another_builds_daemon_as_running_and_leaves_it_alone() {
    let root = Root::new();
    root.write(&built(66, "daemon-other", "uuid:old"));
    let replacer = Arc::new(FakeReplacer::expecting(Some("uuid:ours")));
    let lifecycle = Setup { replacer: Some(replacer.clone()), ..Setup::default() }.build(&root);

    let DaemonStatus::Running(daemon) = lifecycle.inner.status().await else { panic!("expected running") };
    assert_eq!(daemon.process_id, 66);
    assert_eq!(replacer.requests(), 0);
}
