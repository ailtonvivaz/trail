//! Device ownership among the Trails on this host, kept in one shared folder.
//!
//! Per device:
//! - `<device>.lock`: locked by the owning daemon for as long as it owns the device. The system drops
//!   the lock when that process dies, so a crashed daemon never keeps a device.
//! - `<device>.holder.json`: who holds the lock, for the message the user sees.
//! - `<device>.release.json`: another Trail asking for the device. The holder lets go, and until the
//!   asking Trail takes it (or the request expires) nobody else may: the holder's own clients,
//!   reconnecting, are told the device is in use instead of taking it back.
//! - `<device>.release-ack.json`: the holder's answer to that request and where it is in letting go,
//!   so the asking Trail tells a holder that never answered from one still ending its Session.
//! - `<device>.heartbeat.lock` and `.heartbeat.holder.json`: the same pair for the exclusive Wi-Fi
//!   heartbeat of a physical device.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs::{File, TryLockError};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use trail_base::this_host;

use async_trait::async_trait;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use tokio::sync::{oneshot, watch};
use tokio::time::Instant;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_device::{
    DeviceHolder, DeviceOwnership, DeviceOwnershipRegistry, DeviceReleasePhase, OwnedDeviceSet, ReleaseRequestHandler,
};
use trail_host::paths::{HOME_ENVIRONMENT_KEY, current_executable, standardized};
use trail_host::user_files::{create_user_directory, open_user_lock_file};
use trail_host::{DirectoryWatch, DirectoryWatchEvent};
use trail_logging::{Area, LogValue, Logger};

use crate::atomic_file;

static LOG: Logger = Logger::new(Area::Daemon, "device-ownership");

/// A release request outlives its Trail's wait so that Trail can open its Session, but not forever:
/// one never acted on stops reserving the device.
const REQUEST_LIFETIME_MILLISECONDS: i64 = 120_000;
/// Safety net while nothing stands: a holder that died leaves its stale files and no event (the
/// system drops its lock silently), and a watch on a folder that was moved is started again.
const SAFETY_INTERVAL: Duration = Duration::from_secs(30);
/// While a request stands against a device this daemon owns, it is handed to `release` again at this
/// pace until the device is let go (a retry, not a poll: the holder's own work gates it).
const RETRY_INTERVAL: Duration = Duration::from_secs(1);
/// While this daemon waits for a holder to let go, the lock (system state, no file event) is probed
/// at most this far apart; file events wake the wait sooner.
const REQUEST_PROBE_INTERVAL: Duration = Duration::from_secs(1);
/// After a file event, the wait lets the holder's unlock land: it follows its file removals by
/// microseconds, and the event is delivered before the lock is free.
const SETTLE: Duration = Duration::from_millis(20);
/// How long a holder has to answer a request before the asking Trail says it did not.
const ACKNOWLEDGEMENT_TIMEOUT: Duration = Duration::from_secs(5);

/// Discovery checks the request under its connection lock, immediately before giving up the socket.
pub type HeartbeatReleaseHandler = Arc<dyn Fn(DeviceId, &dyn Fn() -> bool) + Send + Sync>;

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReleaseRequest {
    requester: DeviceHolder,
    requested_at_milliseconds: i64,
    /// A Session already holds the lock and needs only the Wi-Fi connection.
    #[serde(default)]
    heartbeat_only: bool,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReleaseAcknowledgement {
    requested_at_milliseconds: i64,
    holder: DeviceHolder,
    phase: DeviceReleasePhase,
    updated_at_milliseconds: i64,
}

/// What a [`FileDeviceOwnershipRegistry`] is made of.
#[derive(Clone)]
pub struct FileDeviceOwnershipRegistryConfiguration {
    /// The folder every Trail of this user shares.
    pub directory: PathBuf,
    /// This daemon's data folder: what tells one Trail from another.
    pub data_home: PathBuf,
    pub executable: Option<PathBuf>,
    pub build_identity: Option<String>,
    pub process_id: i32,
    pub process_is_alive: Arc<dyn Fn(i32) -> bool + Send + Sync>,
    /// Wall-clock milliseconds since 1970.
    pub now: Arc<dyn Fn() -> i64 + Send + Sync>,
    pub acknowledgement_timeout: Duration,
}

impl FileDeviceOwnershipRegistryConfiguration {
    pub fn new(directory: PathBuf, data_home: PathBuf) -> Self {
        Self {
            directory,
            data_home,
            executable: current_executable(),
            build_identity: trail_host::identity::current_build_identity(),
            process_id: trail_host::current_process_id(),
            process_is_alive: Arc::new(trail_host::process_is_alive),
            now: Arc::new(|| {
                let elapsed = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
                i64::try_from(elapsed.as_millis()).unwrap_or(i64::MAX)
            }),
            acknowledgement_timeout: ACKNOWLEDGEMENT_TIMEOUT,
        }
    }
}

#[derive(Default)]
struct State {
    owned: HashSet<DeviceId>,
    /// Devices whose exclusive Wi-Fi heartbeat this daemon holds (not Session ownership, so never
    /// published in `owned_devices`, but coordinated across the Trails on this host).
    heartbeats: HashSet<DeviceId>,
    /// The request each owned or heartbeat-held device is answering, by its time.
    answering: HashMap<DeviceId, i64>,
    session_release: Option<ReleaseRequestHandler>,
    heartbeat_release: Option<HeartbeatReleaseHandler>,
    /// Dropping it stops the release watch once the handler it may be running returns.
    release_watch: Option<oneshot::Sender<()>>,
    directory_watch: Option<InstalledWatch>,
    installed_watches: u64,
}

/// The watch on the shared folder, started lazily and again after the folder went away.
struct InstalledWatch {
    /// Tells an installation from the next: the end of a stale one never drops its successor.
    number: u64,
    _task: OwnedTask<()>,
}

pub struct FileDeviceOwnershipRegistry {
    inner: Arc<Inner>,
}

struct Inner {
    me: Weak<Self>,
    configuration: FileDeviceOwnershipRegistryConfiguration,
    data_home: String,
    state: Mutex<State>,
    published: OwnedDeviceSet,
    /// Marked at every change of the shared folder: a file created, replaced or removed in it. Each
    /// reader keeps what it last saw, so a change that lands while it is busy is not lost.
    changes: watch::Sender<()>,
}

/// Waits for the next change of the shared folder, or `timeout`. `None` once the registry is gone;
/// otherwise whether something changed.
async fn wait_for_change(changes: &mut watch::Receiver<()>, timeout: Duration) -> Option<bool> {
    match tokio::time::timeout(timeout, changes.changed()).await {
        Ok(Ok(())) => Some(true),
        Ok(Err(_)) => None,
        Err(_) => Some(false),
    }
}

impl FileDeviceOwnershipRegistry {
    pub fn new(configuration: FileDeviceOwnershipRegistryConfiguration) -> Self {
        let data_home = standardized(&configuration.data_home).display().to_string();
        Self {
            inner: Arc::new_cyclic(|me| Inner {
                me: me.clone(),
                configuration,
                data_home,
                state: Mutex::default(),
                published: OwnedDeviceSet::new(),
                changes: watch::Sender::new(()),
            }),
        }
    }

    /// Acquires the exclusive Wi-Fi heartbeat lease for `device_id`, returning `None` when another
    /// Trail holds the device (Session or heartbeat) or has a standing release request for it. Does
    /// not enter `owned_devices`: holding a heartbeat alone never starts crash watching.
    pub fn acquire_heartbeat(&self, device_id: &DeviceId) -> Option<Box<dyn DeviceOwnership>> {
        self.inner.acquire_heartbeat(device_id)
    }

    /// Whether another Trail holds some device of `namespaces` now. The files only carry a sanitized
    /// name, so the namespace is read from its prefix (namespaces never need sanitizing). Reading
    /// only: what lets a daemon leave a shared resource (the adb server) alone while another Trail
    /// drives a device through it.
    pub fn another_trail_holds_device(&self, namespaces: &[DeviceNamespace]) -> bool {
        self.inner.another_trail_holds_device(namespaces)
    }

    /// Registers the handler called when another Trail asks this daemon to surrender a device whose
    /// Wi-Fi heartbeat it holds.
    pub fn watch_heartbeat_release_requests(&self, release: HeartbeatReleaseHandler) {
        self.inner.state().heartbeat_release = Some(release);
        self.inner.ensure_release_watch();
    }

    /// What the user can do when the other Trail does not let go: quit it, or stop its daemon by its
    /// data folder, then take the device over again.
    pub fn remediation(holder: &DeviceHolder) -> String {
        if holder.data_home.is_empty() {
            return concat!("Quit the other Trail on ", this_host!(), ", then take the device over again.").to_owned();
        }
        let folder = format!("'{}'", holder.data_home.replace('\'', "'\\''"));
        format!(
            "Quit the other Trail (data folder {}) or stop its daemon with \
             `{HOME_ENVIRONMENT_KEY}={folder} trail daemon stop`, then take the device over again.",
            holder.data_home
        )
    }
}

#[async_trait]
impl DeviceOwnershipRegistry for FileDeviceOwnershipRegistry {
    fn acquire(&self, device_id: &DeviceId) -> TrailResult<Box<dyn DeviceOwnership>> {
        self.inner.acquire(device_id)
    }

    fn owned_devices(&self) -> EventStream<BTreeSet<DeviceId>> {
        self.inner.published.observe()
    }

    fn foreign_holder(&self, device_id: &DeviceId) -> Option<DeviceHolder> {
        self.inner.foreign_holder(device_id)
    }

    fn holder_changes(&self) -> EventStream<()> {
        self.inner.holder_changes()
    }

    async fn request_release(
        &self,
        device_id: &DeviceId,
        timeout_nanoseconds: u64,
    ) -> TrailResult<Option<DeviceHolder>> {
        self.inner.request_release(device_id, Duration::from_nanos(timeout_nanoseconds)).await
    }

    fn watch_release_requests(&self, release: ReleaseRequestHandler) {
        self.inner.state().session_release = Some(release);
        self.inner.ensure_release_watch();
    }

    fn report_release_phase(&self, device_id: &DeviceId, phase: DeviceReleasePhase) {
        self.inner.report_release_phase(device_id, phase);
    }

    fn stop_watching(&self) {
        let mut state = self.inner.state();
        state.release_watch = None;
        state.session_release = None;
        state.heartbeat_release = None;
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn me(&self) -> DeviceHolder {
        DeviceHolder {
            process_id: self.configuration.process_id,
            data_home: self.data_home.clone(),
            executable: self.configuration.executable.as_ref().map(|path| path.display().to_string()),
            build_identity: self.configuration.build_identity.clone(),
            since_milliseconds: (self.configuration.now)(),
        }
    }

    fn check_reservation(&self, device_id: &DeviceId) -> TrailResult<()> {
        if let Some(request) = self.foreign_request(device_id, self.configuration.process_id) {
            return Err(request.requester.in_use_error(
                device_id,
                Some(concat!("Another Trail on ", this_host!(), " is taking this device over.")),
            ));
        }
        Ok(())
    }

    fn acquire(&self, device_id: &DeviceId) -> TrailResult<Box<dyn DeviceOwnership>> {
        let me = self.me();
        self.check_reservation(device_id)?;
        self.ensure_directory()?;
        self.start_watching_directory();
        let lock = open_user_lock_file(&self.path(device_id, "lock")).map_err(|error| {
            let code = error.raw_os_error().unwrap_or_default();
            LOG.debug(
                "Could not open the ownership lock",
                &[("device", LogValue::public(device_id.clone())), ("errno", LogValue::public(code))],
            );
            TrailError::new(TrailErrorCode::Internal, "Could not open the device's ownership lock.")
                .detail("deviceId", device_id.as_str())
                .detail("errno", code.to_string())
        })?;
        if !try_lock(&lock, "Device is held by another Trail", device_id) {
            return Err(self.read_holder(device_id).unwrap_or_else(unknown_holder).in_use_error(device_id, None));
        }
        // A takeover may have reserved the next Session while the previous one was ending.
        self.check_reservation(device_id)?;
        write(&me, &self.path(device_id, "holder.json"));
        // Ask for the exclusive Wi-Fi connection only after winning the Session lock. No other
        // Trail can have a Session to surrender, or open one while the heartbeat changes hands.
        let handoff = self.foreign_heartbeat_holder(device_id, me.process_id).is_some();
        if handoff {
            self.ask_for_release(device_id, me.clone(), true);
        } else if self.pending_request(device_id).is_some_and(|request| request.requester.process_id == me.process_id) {
            remove(&self.path(device_id, "release.json"));
        }
        self.state().owned.insert(device_id.clone());
        self.published.insert(device_id.clone());
        LOG.debug("Owns device", &[("device", LogValue::public(device_id.clone()))]);
        let (registry, device_id) = (self.me.clone(), device_id.clone());
        Ok(Box::new(FileDeviceOwnership::new(lock, move || {
            let Some(registry) = registry.upgrade() else { return };
            let clear_answer = {
                let mut state = registry.state();
                state.owned.remove(&device_id);
                !state.heartbeats.contains(&device_id) && state.answering.remove(&device_id).is_some()
            };
            // A short USB operation may finish before discovery takes the heartbeat.
            if handoff
                && registry
                    .pending_request(&device_id)
                    .is_some_and(|request| request.heartbeat_only && request.requester == me)
            {
                remove(&registry.path(&device_id, "release.json"));
            }
            if registry.read_holder(&device_id).is_some_and(|holder| holder.process_id == me.process_id) {
                remove(&registry.path(&device_id, "holder.json"));
            }
            if clear_answer {
                remove(&registry.path(&device_id, "release-ack.json"));
            }
            registry.published.remove(&device_id);
            LOG.debug("Released device", &[("device", LogValue::public(device_id.clone()))]);
        })))
    }

    fn acquire_heartbeat(&self, device_id: &DeviceId) -> Option<Box<dyn DeviceOwnership>> {
        let me = self.me();
        // Logged where it fails; without the folder there is no lease to take.
        self.ensure_directory().ok()?;
        self.start_watching_directory();
        let lock = match open_user_lock_file(&self.path(device_id, "heartbeat.lock")) {
            Ok(lock) => lock,
            Err(error) => {
                LOG.debug(
                    "Could not open the heartbeat lock",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("errno", LogValue::public(error.raw_os_error().unwrap_or_default())),
                    ],
                );
                return None;
            }
        };
        if !try_lock(&lock, "Heartbeat is held by another Trail", device_id) {
            return None;
        }
        // Check after locking: a Session racing this lease either sees the heartbeat and asks
        // for it, or already holds its lock and prevents this connection from opening.
        if self.foreign_request(device_id, me.process_id).is_some()
            || self.foreign_session_holder(device_id, me.process_id).is_some()
        {
            return None;
        }
        write(&me, &self.path(device_id, "heartbeat.holder.json"));
        // Discovery cannot spend the reservation for the user's next Session.
        if self
            .pending_request(device_id)
            .is_some_and(|request| request.heartbeat_only && request.requester.process_id == me.process_id)
        {
            remove(&self.path(device_id, "release.json"));
        }
        self.state().heartbeats.insert(device_id.clone());
        LOG.debug("Acquired Wi-Fi heartbeat lease", &[("device", LogValue::public(device_id.clone()))]);
        let (registry, device_id) = (self.me.clone(), device_id.clone());
        Some(Box::new(FileDeviceOwnership::new(lock, move || {
            let Some(registry) = registry.upgrade() else { return };
            let clear_answer = {
                let mut state = registry.state();
                state.heartbeats.remove(&device_id);
                !state.owned.contains(&device_id) && state.answering.remove(&device_id).is_some()
            };
            if registry.read_heartbeat_holder(&device_id).is_some_and(|holder| holder.process_id == me.process_id) {
                remove(&registry.path(&device_id, "heartbeat.holder.json"));
            }
            if clear_answer {
                remove(&registry.path(&device_id, "release-ack.json"));
            }
            LOG.debug("Released Wi-Fi heartbeat lease", &[("device", LogValue::public(device_id.clone()))]);
        })))
    }

    fn holder_changes(&self) -> EventStream<()> {
        self.start_watching_directory();
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut changes = self.changes.subscribe();
        let registry = self.me.clone();
        let relayed = sender.clone();
        let relay = OwnedTask::spawn(async move {
            relayed.send(());
            // A file event, or the safety net: a holder that died changes no file.
            while wait_for_change(&mut changes, SAFETY_INTERVAL).await.is_some() {
                if let Some(registry) = registry.upgrade() {
                    registry.start_watching_directory();
                }
                relayed.send(());
            }
            relayed.finish();
        });
        sender.on_termination(move |_| drop(relay));
        stream
    }

    fn foreign_holder(&self, device_id: &DeviceId) -> Option<DeviceHolder> {
        let my_process_id = self.configuration.process_id;
        self.foreign_request(device_id, my_process_id)
            .map(|request| request.requester)
            .or_else(|| self.foreign_session_holder(device_id, my_process_id))
    }

    fn foreign_request(&self, device_id: &DeviceId, my_process_id: i32) -> Option<ReleaseRequest> {
        self.pending_request(device_id).filter(|request| request.requester.process_id != my_process_id)
    }

    fn foreign_session_holder(&self, device_id: &DeviceId, my_process_id: i32) -> Option<DeviceHolder> {
        if !self.is_session_locked(device_id) {
            return None;
        }
        let holder = self.read_holder(device_id).unwrap_or_else(unknown_holder);
        (holder.process_id != my_process_id).then_some(holder)
    }

    fn foreign_heartbeat_holder(&self, device_id: &DeviceId, my_process_id: i32) -> Option<DeviceHolder> {
        if !self.is_heartbeat_locked(device_id) {
            return None;
        }
        let holder = self.read_heartbeat_holder(device_id).unwrap_or_else(unknown_holder);
        (holder.process_id != my_process_id).then_some(holder)
    }

    fn another_trail_holds_device(&self, namespaces: &[DeviceNamespace]) -> bool {
        let names = match std::fs::read_dir(&self.configuration.directory) {
            Ok(entries) => entries.filter_map(Result::ok).filter_map(|entry| entry.file_name().into_string().ok()),
            Err(error) => {
                LOG.debug(
                    "device owners folder unreadable; no other holder assumed",
                    &[("error", LogValue::error(&error))],
                );
                return false;
            }
        };
        let prefixes: Vec<_> = namespaces.iter().map(|namespace| format!("{}_", namespace.as_str())).collect();
        for name in names {
            let Some(stem) = name.strip_suffix(".lock") else { continue };
            if stem.ends_with(".heartbeat")
                || !prefixes.iter().any(|prefix| name.starts_with(prefix))
                || !is_locked(&self.configuration.directory.join(&name))
            {
                continue;
            }
            let Some(holder) = read(&self.configuration.directory.join(format!("{stem}.holder.json"))) else {
                return true;
            };
            match holder {
                Ok(DeviceHolder { process_id, .. }) if process_id == self.configuration.process_id => {}
                Ok(_) => return true,
                Err(error) => {
                    LOG.debug(
                        "Unreadable device holder; counted as another Trail",
                        &[("error", LogValue::error(&error))],
                    );
                    return true;
                }
            }
        }
        false
    }

    fn ask_for_release(&self, device_id: &DeviceId, requester: DeviceHolder, heartbeat_only: bool) -> ReleaseRequest {
        let request =
            ReleaseRequest { requester, requested_at_milliseconds: (self.configuration.now)(), heartbeat_only };
        remove(&self.path(device_id, "release-ack.json"));
        write(&request, &self.path(device_id, "release.json"));
        request
    }

    async fn request_release(&self, device_id: &DeviceId, timeout: Duration) -> TrailResult<Option<DeviceHolder>> {
        let me = self.me();
        // An explicit takeover may still reserve the heartbeat before opening its Session.
        let Some(previous) =
            self.foreign_holder(device_id).or_else(|| self.foreign_heartbeat_holder(device_id, me.process_id))
        else {
            return Ok(None);
        };
        self.ensure_directory()?;
        self.start_watching_directory();
        let mut changes = self.changes.subscribe();
        // A holder of another build may predate the answer file and still let go: only a holder of
        // this build is called unresponsive early; any other gets the whole wait.
        let answers_requests = previous.build_identity.is_some() && previous.build_identity == me.build_identity;
        let request = self.ask_for_release(device_id, me, false);
        LOG.notice(
            "Asked another Trail to release a device",
            &[
                ("device", LogValue::public(device_id.clone())),
                ("holder.pid", LogValue::public(previous.process_id)),
                ("holder.home", LogValue::private(&previous.data_home)),
            ],
        );
        let start = Instant::now();
        let acknowledgement_deadline = start + self.configuration.acknowledgement_timeout.min(timeout);
        let deadline = start + timeout;
        let mut phase: Option<DeviceReleasePhase> = None;
        loop {
            // Our discovery may have taken the heartbeat before this task woke up.
            let requester = request.requester.process_id;
            if self.foreign_session_holder(device_id, requester).is_none()
                && self.foreign_heartbeat_holder(device_id, requester).is_none()
            {
                LOG.notice(
                    "Another Trail released a device",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("holder.pid", LogValue::public(previous.process_id)),
                        ("elapsed.ms", LogValue::public(start.elapsed().as_millis())),
                    ],
                );
                return Ok(Some(previous));
            }
            if let Some(answer) = self.read_acknowledgement(device_id)
                && answer.requested_at_milliseconds == request.requested_at_milliseconds
            {
                if phase != Some(answer.phase) {
                    LOG.notice(
                        "Another Trail is releasing a device",
                        &[
                            ("device", LogValue::public(device_id.clone())),
                            ("phase", LogValue::public(answer.phase.as_str())),
                        ],
                    );
                }
                phase = Some(answer.phase);
            }
            let current = Instant::now();
            let nearest = if phase.is_none() && answers_requests { acknowledgement_deadline } else { deadline };
            if phase.is_none() && current >= nearest {
                let failure = release_failure(
                    device_id,
                    &previous,
                    "holder_unresponsive",
                    None,
                    "The other Trail did not answer. Quit it or stop its daemon, then try again.",
                );
                return Err(self.withdraw(&request, device_id, failure));
            }
            if current >= deadline {
                let failure = release_failure(
                    device_id,
                    &previous,
                    "holder_still_releasing",
                    phase,
                    "The other Trail is still letting the device go. Try again in a moment.",
                );
                return Err(self.withdraw(&request, device_id, failure));
            }
            // Woken by the folder's events (the answer, the holder's files going); the lock itself
            // raises none, so the wait never outlasts the probe interval or the nearest deadline.
            let wait = nearest.saturating_duration_since(current).max(Duration::from_millis(1));
            // `None` is unreachable here: this registry, which signals the changes, is borrowed.
            if wait_for_change(&mut changes, wait.min(REQUEST_PROBE_INTERVAL)).await == Some(true) {
                tokio::time::sleep(SETTLE).await;
            }
        }
    }

    /// Takes this Trail's request back after it failed, so it stops reserving the device.
    fn withdraw(&self, request: &ReleaseRequest, device_id: &DeviceId, failure: TrailError) -> TrailError {
        if self.pending_request(device_id).as_ref() == Some(request) {
            remove(&self.path(device_id, "release.json"));
        }
        LOG.notice(
            "Another Trail did not release a device",
            &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(&failure))],
        );
        failure
    }

    fn ensure_release_watch(&self) {
        self.start_watching_directory();
        let mut state = self.state();
        if state.release_watch.is_some() {
            return;
        }
        let (stop, mut stopped) = oneshot::channel();
        state.release_watch = Some(stop);
        let mut changes = self.changes.subscribe();
        let registry = self.me.clone();
        // On its own, not owned: stopping the watch never cuts a handler that is letting a device go.
        tokio::spawn(async move {
            // The first pass is at once (a request may already stand); then a file event wakes it,
            // or the interval: the retry pace while a request stands, the safety net otherwise.
            let mut interval = None;
            loop {
                if let Some(interval) = interval {
                    tokio::select! {
                        // Nothing is ever sent: it resolves when the sender goes.
                        _ = &mut stopped => return,
                        woken = wait_for_change(&mut changes, interval) => if woken.is_none() { return },
                    }
                }
                let Some(registry) = registry.upgrade() else { return };
                registry.start_watching_directory();
                let standing = registry.standing_requests();
                interval = Some(if standing.is_empty() { SAFETY_INTERVAL } else { RETRY_INTERVAL });
                for (device_id, request) in standing {
                    let (session, heartbeat) = {
                        let state = registry.state();
                        (
                            state
                                .session_release
                                .clone()
                                .filter(|_| !request.heartbeat_only && state.owned.contains(&device_id)),
                            state.heartbeat_release.clone().filter(|_| state.heartbeats.contains(&device_id)),
                        )
                    };
                    if let Some(heartbeat) = heartbeat {
                        heartbeat(device_id.clone(), &|| {
                            // A short Session can withdraw its request while discovery is busy.
                            if registry.pending_request(&device_id).as_ref() != Some(&request) {
                                return false;
                            }
                            let state = registry.state();
                            state.heartbeats.contains(&device_id)
                                && !(request.heartbeat_only && state.owned.contains(&device_id))
                        });
                    }
                    if let Some(session) = session
                        && registry.pending_request(&device_id).as_ref() == Some(&request)
                    {
                        session(device_id, request.requester).await;
                    }
                }
            }
        });
    }

    fn report_release_phase(&self, device_id: &DeviceId, phase: DeviceReleasePhase) {
        let Some(requested_at) = self.state().answering.get(device_id).copied() else { return };
        if self
            .read_acknowledgement(device_id)
            .is_some_and(|answer| answer.requested_at_milliseconds == requested_at && answer.phase == phase)
        {
            return;
        }
        let answer = ReleaseAcknowledgement {
            requested_at_milliseconds: requested_at,
            holder: self.me(),
            phase,
            updated_at_milliseconds: (self.configuration.now)(),
        };
        write(&answer, &self.path(device_id, "release-ack.json"));
    }

    /// Follows the shared folder, so a request, an answer or a holder change wakes the readers at
    /// once. Idempotent; started again once a folder that was moved or removed is back.
    fn start_watching_directory(&self) {
        let mut state = self.state();
        if state.directory_watch.is_some() {
            return;
        }
        let unwatchable = |cause: &dyn std::fmt::Display| {
            LOG.debug("Shared device owners folder not watchable", &[("cause", LogValue::private(cause))]);
        };
        if let Err(error) = self.ensure_directory() {
            return unwatchable(&error);
        }
        let mut watch = match DirectoryWatch::start(&self.configuration.directory) {
            Ok(watch) => watch,
            Err(error) => return unwatchable(&error),
        };
        state.installed_watches += 1;
        let number = state.installed_watches;
        let registry = self.me.clone();
        let task = OwnedTask::spawn(async move {
            loop {
                let event = watch.next().await;
                let Some(registry) = registry.upgrade() else { return };
                if !matches!(event, Ok(DirectoryWatchEvent::Changed)) {
                    // The folder itself went: this watch sees a dead folder. The next reader starts
                    // one on the folder that is there now.
                    registry.reset_directory_watch(number, event.err());
                    registry.changes.send_replace(());
                    return;
                }
                registry.changes.send_replace(());
            }
        });
        state.directory_watch = Some(InstalledWatch { number, _task: task });
        drop(state);
        LOG.debug("Watching the shared device owners folder", &[]);
    }

    fn reset_directory_watch(&self, number: u64, error: Option<io::Error>) {
        let dropped = {
            let mut state = self.state();
            if state.directory_watch.as_ref().is_none_or(|watch| watch.number != number) {
                return;
            }
            state.directory_watch.take()
        };
        drop(dropped);
        match error {
            Some(error) => {
                LOG.debug("The shared device owners folder watch failed", &[("error", LogValue::error(&error))]);
            }
            None => LOG.debug("The shared device owners folder moved or was removed; the watch is reset", &[]),
        }
    }

    /// Requests standing against devices this daemon still owns. A new one is acknowledged at once;
    /// every one is handed back on each tick until the device is let go, so a holder whose first
    /// answer could not let go (a Session starting, ending or in quarantine) tries again.
    fn standing_requests(&self) -> Vec<(DeviceId, ReleaseRequest)> {
        let held: HashSet<DeviceId> = {
            let state = self.state();
            state.owned.union(&state.heartbeats).cloned().collect()
        };
        let mut standing = Vec::new();
        for device_id in held {
            let Some(request) = self.foreign_request(&device_id, self.configuration.process_id) else {
                self.state().answering.remove(&device_id);
                continue;
            };
            let answered = self.state().answering.insert(device_id.clone(), request.requested_at_milliseconds);
            if answered != Some(request.requested_at_milliseconds) {
                LOG.notice(
                    "Another Trail asked for a device",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("requester.pid", LogValue::public(request.requester.process_id)),
                        ("requester.home", LogValue::private(&request.requester.data_home)),
                    ],
                );
                self.report_release_phase(&device_id, DeviceReleasePhase::Acknowledged);
            }
            standing.push((device_id, request));
        }
        standing
    }

    /// A release request still in force: its Trail alive and the request recent.
    fn pending_request(&self, device_id: &DeviceId) -> Option<ReleaseRequest> {
        let file = self.path(device_id, "release.json");
        let request: ReleaseRequest = match read(&file)? {
            Ok(request) => request,
            Err(error) => {
                LOG.debug(
                    "Unreadable release request",
                    &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(&error))],
                );
                remove(&file);
                return None;
            }
        };
        let age = (self.configuration.now)().saturating_sub(request.requested_at_milliseconds);
        // A handoff cannot reserve a device beyond the Session that asked, even after a crash.
        if request.heartbeat_only
            && (!self.is_session_locked(device_id) || self.read_holder(device_id).as_ref() != Some(&request.requester))
        {
            return None;
        }
        if age >= REQUEST_LIFETIME_MILLISECONDS || !(self.configuration.process_is_alive)(request.requester.process_id)
        {
            remove(&file);
            return None;
        }
        Some(request)
    }

    fn read_acknowledgement(&self, device_id: &DeviceId) -> Option<ReleaseAcknowledgement> {
        read(&self.path(device_id, "release-ack.json"))?
            .inspect_err(|error| {
                LOG.debug(
                    "Unreadable release answer",
                    &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(error))],
                );
            })
            .ok()
    }

    fn read_holder(&self, device_id: &DeviceId) -> Option<DeviceHolder> {
        read_holder_file(&self.path(device_id, "holder.json"))
    }

    fn read_heartbeat_holder(&self, device_id: &DeviceId) -> Option<DeviceHolder> {
        read_holder_file(&self.path(device_id, "heartbeat.holder.json"))
    }

    /// Whether some process holds the device's lock. A fresh handle conflicts even with this
    /// process's own hold, so the caller tells "mine" apart by the holder file.
    fn is_session_locked(&self, device_id: &DeviceId) -> bool {
        is_locked(&self.path(device_id, "lock"))
    }

    fn is_heartbeat_locked(&self, device_id: &DeviceId) -> bool {
        is_locked(&self.path(device_id, "heartbeat.lock"))
    }

    fn ensure_directory(&self) -> TrailResult<()> {
        create_user_directory(&self.configuration.directory).map_err(|error| {
            LOG.debug("Could not create the shared device owners folder", &[("error", LogValue::error(&error))]);
            TrailError::new(TrailErrorCode::Internal, "Could not create the shared device owners folder.")
                .detail("cause", error.to_string())
        })
    }

    fn path(&self, device_id: &DeviceId, suffix: &str) -> PathBuf {
        let plain = |c: char| if c.is_alphabetic() || c.is_numeric() || c == '-' { c } else { '_' };
        let name: String = device_id.as_str().chars().map(plain).collect();
        self.configuration.directory.join(format!("{name}.{suffix}"))
    }
}

/// Stands for a holder that wrote no readable name.
fn unknown_holder() -> DeviceHolder {
    DeviceHolder {
        process_id: 0,
        data_home: String::new(),
        executable: None,
        build_identity: None,
        since_milliseconds: 0,
    }
}

fn release_failure(
    device_id: &DeviceId,
    holder: &DeviceHolder,
    reason: &str,
    phase: Option<DeviceReleasePhase>,
    message: &str,
) -> TrailError {
    let mut failure = TrailError::new(TrailErrorCode::Timeout, message).retryable(true);
    failure.details = holder.in_use_error(device_id, None).details;
    failure = failure.detail("reason", reason);
    if let Some(phase) = phase {
        failure = failure.detail("holderPhase", phase.as_str());
    }
    failure.detail("remediation", FileDeviceOwnershipRegistry::remediation(holder))
}

/// Takes the lock without waiting; `held` is what is logged when it is not free.
fn try_lock(file: &File, held: &'static str, device_id: &DeviceId) -> bool {
    match file.try_lock() {
        Ok(()) => true,
        Err(TryLockError::WouldBlock) => {
            LOG.debug(held, &[("device", LogValue::public(device_id.clone()))]);
            false
        }
        Err(TryLockError::Error(error)) => {
            LOG.debug(held, &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(&error))]);
            false
        }
    }
}

fn is_locked(path: &Path) -> bool {
    // No file: nobody ever held it.
    let Ok(file) = File::open(path) else { return false };
    // The lock taken to look goes with the handle.
    file.try_lock().is_err()
}

fn read_holder_file(file: &Path) -> Option<DeviceHolder> {
    read(file)?
        .inspect_err(|error| {
            LOG.debug(
                "Unreadable device holder",
                &[("path", LogValue::private(file.display())), ("error", LogValue::error(error))],
            );
        })
        .ok()
}

/// The document in `file`; `None` when there is no file to read.
fn read<T: DeserializeOwned>(file: &Path) -> Option<serde_json::Result<T>> {
    let data = std::fs::read(file).ok()?;
    Some(serde_json::from_slice(&data))
}

fn write(value: &impl Serialize, file: &Path) {
    let written = serde_json::to_vec(value).map_err(io::Error::from).and_then(|data| atomic_file::replace(file, &data));
    if let Err(error) = written {
        LOG.debug(
            "Could not write an ownership file",
            &[("path", LogValue::private(file.display())), ("error", LogValue::error(&error))],
        );
    }
}

fn remove(file: &Path) {
    match std::fs::remove_file(file) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => LOG.debug(
            "Could not remove an ownership file",
            &[("path", LogValue::private(file.display())), ("error", LogValue::error(&error))],
        ),
    }
}

/// One held lock, let go once: when asked or when dropped.
struct FileDeviceOwnership {
    held: Mutex<Option<HeldDevice>>,
}

struct HeldDevice {
    lock: File,
    on_release: Box<dyn FnOnce() + Send>,
}

impl FileDeviceOwnership {
    fn new(lock: File, on_release: impl FnOnce() + Send + 'static) -> Self {
        Self { held: Mutex::new(Some(HeldDevice { lock, on_release: Box::new(on_release) })) }
    }
}

impl DeviceOwnership for FileDeviceOwnership {
    fn release(&self) {
        let held = self.held.lock().unwrap_or_else(PoisonError::into_inner).take();
        let Some(HeldDevice { lock, on_release }) = held else { return };
        // Who held it goes first: a reader that finds the lock free must not read a stale holder.
        on_release();
        if let Err(error) = lock.unlock() {
            LOG.debug("Lock release failed; it goes when the file closes", &[("error", LogValue::error(&error))]);
        }
    }
}

impl Drop for FileDeviceOwnership {
    fn drop(&mut self) {
        self.release();
    }
}
