//! The passive log companion of the application under test: while a Session generation of a physical
//! device lives, it follows the application's pid on the `os_trace_relay` stream the generation's
//! readers share, and feeds the generation's log ring. That is what lets a backfill answer with
//! the lines of the last seconds even when nobody was following (the first backfill after the app
//! crashed, for example).
//!
//! It is a companion, not an owner: it reaches the device through a `PassiveSessionAccess` (no lease,
//! never opens or keeps a Session) and ends with the generation, before the teardown starts.
//!
//! The application is the Session's selected one; with none, nothing is streamed. Nothing polls: the
//! companion looks the pid up again, with one process read, on
//! - the connection's activity signal (Trail launched, activated, opened a URL or sent input),
//! - a change of the selected application,
//! - the end of the followed process (the termination monitor), and
//! - the end of its own log stream.
//!
//! A relaunch the person does by hand while no Trail action follows is seen at the next one of these.
//!
//! The stream costs the phone part of a core for as long as it is open. When for `idle` Trail did
//! nothing on the device and nobody touched the application on the phone itself, the companion stops
//! following; the next action of Trail starts it again. Lines of the time in between are not in the
//! ring, and its coverage says so.

use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use tokio_util::sync::{CancellationToken, DropGuard};
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventSender, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult,
    event_stream,
};
use trail_ios_device_contracts::{
    IosDeviceActivitySignal, IosDeviceChannel, IosDeviceChannelEvent, IosDeviceLogBatch, IosDeviceLogEntry,
    IosDeviceLogLines, IosDeviceLogsConnection,
};
use trail_logging::LogValue;
use trail_session::{PassiveSessionAccess, SessionGenerationEvent};
use trail_tools::SessionGenerationCompanion;

use crate::{
    IosDeviceApplicationProcessResolver, IosDeviceCallError, IosDeviceDiagnosticsClock, IosDeviceDiagnosticsProvider,
    IosDeviceLogRing, IosDeviceLogRingFeed, IosDeviceLogsErrors, IosDeviceToolCall, IosDeviceToolsLog,
    IosDeviceToolsPolicy,
};

const OPERATION: &str = "log companion";

type ChannelCell = Arc<Mutex<Option<Arc<dyn IosDeviceChannel>>>>;

fn lock<T>(cell: &Mutex<T>) -> MutexGuard<'_, T> {
    cell.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Clone)]
pub struct IosDeviceLogCompanion {
    policy: IosDeviceToolsPolicy,
    failure_cooldown: Duration,
    idle: Duration,
    now: IosDeviceDiagnosticsClock,
}

struct Live {
    session_id: String,
    generation: u64,
    stop: DropGuard,
    task: tokio::task::JoinHandle<()>,
}

impl Live {
    async fn close(self) {
        drop(self.stop);
        if let Err(error) = self.task.await {
            IosDeviceToolsLog::LOGS.debug("the log companion task failed", &[("error", LogValue::error(&error))]);
        }
    }
}

/// What one generation holds open for the followed process: its log stream, its termination monitor,
/// the ring's feed, and the end flags set by its own channels.
struct Open {
    application_id: String,
    log_channel: Arc<dyn IosDeviceChannel>,
    monitor: Option<Arc<dyn IosDeviceChannel>>,
    feed: IosDeviceLogRingFeed,
    stream_ended: Arc<AtomicBool>,
    process_ended: Arc<AtomicBool>,
    /// The application got a touch since the last idle check.
    touched: Arc<AtomicBool>,
}

/// The generation the loop follows.
struct Followed {
    access: PassiveSessionAccess,
    ring: Arc<IosDeviceLogRing>,
    wake: EventSender<()>,
    stop: CancellationToken,
    open: Option<Open>,
    last_failure: Option<(String, SystemTime)>,
}

impl IosDeviceLogCompanion {
    pub const DEFAULT_FAILURE_COOLDOWN: Duration = Duration::from_secs(10);

    /// How long the companion follows after the last use of the device. A touch on the phone counts
    /// when the time runs out, so after one it follows for up to twice as long.
    pub const DEFAULT_IDLE: Duration = Duration::from_secs(60);

    pub fn new(
        policy: IosDeviceToolsPolicy,
        failure_cooldown: Duration,
        idle: Duration,
        now: IosDeviceDiagnosticsClock,
    ) -> Self {
        Self { policy, failure_cooldown, idle, now }
    }

    /// Follows the generations of one device (the Runtime's `session_generations`) until the stream
    /// ends or the future is dropped; at the end the companion of the live generation is closed.
    pub async fn run(&self, mut generations: EventStream<SessionGenerationEvent>) {
        let mut live: Option<Live> = None;
        while let Some(event) = generations.next().await {
            match event {
                SessionGenerationEvent::Ready(access) => {
                    if let Some(previous) = live.take() {
                        previous.close().await;
                    }
                    let stop = CancellationToken::new();
                    let session_id = access.session_id().to_owned();
                    let generation = access.generation();
                    let companion = self.clone();
                    let task = tokio::spawn({
                        let stop = stop.clone();
                        async move { companion.follow(access, stop).await }
                    });
                    live = Some(Live { session_id, generation, stop: stop.drop_guard(), task });
                }
                SessionGenerationEvent::Ending { session_id, generation } => {
                    let ends = live
                        .as_ref()
                        .is_some_and(|live| live.session_id == session_id && live.generation == generation);
                    if ends && let Some(current) = live.take() {
                        current.close().await;
                    }
                }
            }
        }
        if let Some(current) = live {
            current.close().await;
        }
    }

    /// Keeps the stream on the selected application's current pid until stopped; then closes it and
    /// ends the feed. The ring itself belongs to the connection and goes with the generation.
    async fn follow(&self, access: PassiveSessionAccess, stop: CancellationToken) {
        let device_id = access.device_id().clone();
        let observed = self.observe(&access, &device_id);
        let observation = tokio::select! {
            biased;
            () = stop.cancelled() => return,
            observation = observed => observation,
        };
        let (ring, activity, mut selections) = match observation {
            Ok(observation) => observation,
            Err(error) => {
                IosDeviceToolsLog::LOGS.debug(
                    "the log companion could not start",
                    &[("device", LogValue::id(device_id.as_str())), ("error", LogValue::error(&error))],
                );
                return;
            }
        };

        // Trail's own actions are one source of triggers; the first reading is another (the app may
        // already run).
        let (wake, mut triggers) = event_stream(Buffering::Newest(1));
        let mut actions = activity.subscribe();
        let forward = wake.clone();
        let _forwarder = OwnedTask::spawn(async move {
            while actions.next().await.is_some() {
                forward.send(());
            }
            forward.finish();
        });
        let forward = wake.clone();
        let _selection_forwarder = OwnedTask::spawn(async move {
            while selections.next().await.is_some() {
                forward.send(());
            }
        });
        wake.send(());

        let mut followed = Followed { access, ring, wake, stop: stop.clone(), open: None, last_failure: None };
        loop {
            let trigger = tokio::select! {
                biased;
                () = stop.cancelled() => None,
                trigger = triggers.next() => trigger,
                () = tokio::time::sleep(self.idle), if followed.open.is_some() => {
                    if followed.open.as_ref().is_some_and(|open| open.touched.swap(false, Ordering::AcqRel)) {
                        continue;
                    }
                    if let Some(current) = followed.open.take() {
                        Self::close(current, &followed.ring, &device_id).await;
                    }
                    continue;
                }
            };
            if trigger.is_none() {
                break;
            }
            let mut attempted = None;
            let Err(error) = self.look(&mut followed, &mut attempted).await else {
                continue;
            };
            if matches!(error.code, TrailErrorCode::Cancelled | TrailErrorCode::SessionStale) {
                break;
            }
            if let Some(application_id) = attempted {
                followed.last_failure = Some((application_id, (self.now)()));
            }
            IosDeviceToolsLog::LOGS.debug(
                "the log companion could not read the device",
                &[("device", LogValue::id(device_id.as_str())), ("error", LogValue::error(&error))],
            );
        }
        followed.wake.finish();
        if let Some(current) = followed.open.take() {
            Self::close(current, &followed.ring, &device_id).await;
        }
    }

    /// What the generation's borrow shows: the ring, the activity signal and the selection's changes.
    async fn observe(
        &self,
        access: &PassiveSessionAccess,
        device_id: &DeviceId,
    ) -> TrailResult<(Arc<IosDeviceLogRing>, Arc<IosDeviceActivitySignal>, EventStream<()>)> {
        let (policy, now, device_id) = (self.policy, self.now.clone(), device_id.clone());
        IosDeviceToolCall::run_passive(
            access,
            move |error| IosDeviceLogsErrors::map(error, OPERATION, &device_id),
            move |connection: Arc<dyn IosDeviceLogsConnection>| async move {
                Ok::<_, IosDeviceCallError>((
                    IosDeviceLogRing::of(connection.as_ref(), &policy, &now),
                    connection.activity(),
                    connection.selected_application_changes(),
                ))
            },
        )
        .await
    }

    /// One look at the selected application, on one trigger. `attempted` is set to the application
    /// looked for, so a failure can be held against it.
    async fn look(&self, followed: &mut Followed, attempted: &mut Option<String>) -> TrailResult<()> {
        let device_id = followed.access.device_id().clone();
        let selected = Self::unless_stopped(&followed.stop, Self::selected_application_id(&followed.access)).await?;
        attempted.clone_from(&selected);
        let Some(selected) = selected else {
            if let Some(current) = followed.open.take() {
                Self::close(current, &followed.ring, &device_id).await;
            }
            followed.last_failure = None;
            return Ok(());
        };
        if let Some(current) = followed.open.take() {
            let stream_ended = current.stream_ended.load(Ordering::Acquire);
            let process_ended = current.process_ended.load(Ordering::Acquire);
            let same = current.application_id == selected;
            if !stream_ended && !process_ended && same {
                followed.open = Some(current);
                return Ok(());
            }
            Self::close(current, &followed.ring, &device_id).await;
            // A stream the device ended is not reopened at once: a device that ends it every time
            // would make a loop. The next cue (an action of Trail, the process ending) reads again.
            if stream_ended && !process_ended && same {
                return Ok(());
            }
        }
        if let Some((application_id, at)) = &followed.last_failure
            && *application_id == selected
            && (self.now)().duration_since(*at).is_ok_and(|elapsed| elapsed < self.failure_cooldown)
        {
            return Ok(());
        }
        let wanted =
            Self::unless_stopped(&followed.stop, Self::resolved_pid(&followed.access, selected.clone())).await?;
        followed.last_failure = None;
        if let Some(pid) = wanted {
            // Not raced against the stop: a channel opened halfway would have nobody to close it.
            let open = Self::open_streams(selected, pid, followed).await?;
            followed.open = Some(open);
        }
        Ok(())
    }

    async fn unless_stopped<T>(stop: &CancellationToken, read: impl Future<Output = TrailResult<T>>) -> TrailResult<T> {
        tokio::select! {
            biased;
            () = stop.cancelled() => {
                Err(TrailError::new(TrailErrorCode::Cancelled, "The log companion was stopped."))
            }
            result = read => result,
        }
    }

    /// Reads the Session's currently selected application locally without touching the device.
    async fn selected_application_id(access: &PassiveSessionAccess) -> TrailResult<Option<String>> {
        let device_id = access.device_id().clone();
        IosDeviceToolCall::run_passive(
            access,
            move |error| IosDeviceLogsErrors::map(error, OPERATION, &device_id),
            |connection: Arc<dyn IosDeviceLogsConnection>| async move {
                Ok::<_, IosDeviceCallError>(connection.selected_application_id().await)
            },
        )
        .await
    }

    /// The pid of `application_id`, `None` when it is not running: one process read.
    async fn resolved_pid(access: &PassiveSessionAccess, application_id: String) -> TrailResult<Option<u32>> {
        let device_id = access.device_id().clone();
        IosDeviceToolCall::run_passive(
            access,
            move |error| IosDeviceLogsErrors::map(error, OPERATION, &device_id),
            move |connection: Arc<dyn IosDeviceLogsConnection>| async move {
                let services = connection.device_services()?;
                let apps = services.installed_apps(true).await?;
                let processes = services.running_processes().await?;
                let (pid, _) = IosDeviceApplicationProcessResolver::resolve(&application_id, &apps, &processes);
                Ok::<_, IosDeviceCallError>(pid)
            },
        )
        .await
    }

    async fn open_streams(application_id: String, pid: u32, followed: &Followed) -> TrailResult<Open> {
        let device_id = followed.access.device_id().clone();
        let feed = followed.ring.begin(Some(pid));
        let stream_ended = Arc::new(AtomicBool::new(false));
        let process_ended = Arc::new(AtomicBool::new(false));
        let touched = Arc::new(AtomicBool::new(false));
        // The borrow can fail after the device opened a channel (the generation went away
        // meanwhile): the cells let this side close what was opened.
        let opened_log = ChannelCell::default();
        let opened_monitor = ChannelCell::default();

        let borrowed = {
            let (ring, wake) = (followed.ring.clone(), followed.wake.clone());
            let (stream_ended, process_ended) = (stream_ended.clone(), process_ended.clone());
            let (opened_log, opened_monitor) = (opened_log.clone(), opened_monitor.clone());
            let touched = touched.clone();
            let (error_device, device_id) = (device_id.clone(), device_id.clone());
            IosDeviceToolCall::run_passive(
                &followed.access,
                move |error| IosDeviceLogsErrors::map(error, OPERATION, &error_device),
                move |connection: Arc<dyn IosDeviceLogsConnection>| async move {
                    let logs = connection.log_services()?;
                    let log_device = device_id.clone();
                    let log_wake = wake.clone();
                    let channel = logs
                        .open_log_stream(
                            Some(pid),
                            IosDeviceLogLines::AllButDebug,
                            Arc::new(move |event| {
                                if Self::handle(event, &ring, &log_device, &touched) {
                                    stream_ended.store(true, Ordering::Release);
                                    log_wake.send(());
                                }
                            }),
                        )
                        .await?;
                    *lock(&opened_log) = Some(channel);
                    // The followed process ending is the cue to look again (a relaunch has a new
                    // pid). A device that cannot monitor leaves only the other two cues.
                    let monitor = match connection.device_services() {
                        Ok(services) => {
                            services
                                .open_termination_monitor(
                                    pid,
                                    Arc::new(move |event| {
                                        if matches!(event, IosDeviceChannelEvent::Ended(_)) {
                                            process_ended.store(true, Ordering::Release);
                                            wake.send(());
                                        }
                                    }),
                                )
                                .await
                        }
                        Err(failure) => Err(failure),
                    };
                    match monitor {
                        Ok(channel) => *lock(&opened_monitor) = Some(channel),
                        Err(error) => IosDeviceToolsLog::LOGS.debug(
                            "the log companion could not watch the process",
                            &[("device", LogValue::id(device_id.as_str())), ("error", LogValue::error(&error))],
                        ),
                    }
                    Ok::<_, IosDeviceCallError>(())
                },
            )
            .await
        };

        let log_channel = lock(&opened_log).take();
        let monitor = lock(&opened_monitor).take();
        match (borrowed, log_channel) {
            (Ok(()), Some(log_channel)) => {
                Ok(Open { application_id, log_channel, monitor, feed, stream_ended, process_ended, touched })
            }
            (borrowed, log_channel) => {
                followed.ring.end(feed);
                for channel in [log_channel, monitor].into_iter().flatten() {
                    Self::close_channel(channel.as_ref(), &device_id).await;
                }
                Err(borrowed.err().unwrap_or_else(|| {
                    TrailError::new(TrailErrorCode::Internal, "The log stream opened without a channel.")
                }))
            }
        }
    }

    async fn close(open: Open, ring: &IosDeviceLogRing, device_id: &DeviceId) {
        Self::close_channel(open.log_channel.as_ref(), device_id).await;
        if let Some(monitor) = &open.monitor {
            Self::close_channel(monitor.as_ref(), device_id).await;
        }
        // After the channel closed no line arrives: the ring stops counting this process as seen.
        ring.end(open.feed);
    }

    async fn close_channel(channel: &dyn IosDeviceChannel, device_id: &DeviceId) {
        if let Err(error) = channel.close().await {
            IosDeviceToolsLog::LOGS.debug(
                "the log companion channel did not close cleanly",
                &[("device", LogValue::id(device_id.as_str())), ("error", LogValue::error(&error))],
            );
        }
    }

    /// UIKit writes these lines in the application's own log for every touch it gets, whoever made it,
    /// and none while nobody uses it.
    fn is_touch(entry: &IosDeviceLogEntry) -> bool {
        entry.subsystem.as_deref() == Some("com.apple.UIKit") && entry.category.as_deref() == Some("EventDispatch")
    }

    /// Runs on the generation's thread: decodes and keeps, never blocks. True when the stream ended.
    /// A line that cannot be decoded is logged without its text.
    fn handle(
        event: IosDeviceChannelEvent,
        ring: &IosDeviceLogRing,
        device_id: &DeviceId,
        touched: &AtomicBool,
    ) -> bool {
        match event {
            IosDeviceChannelEvent::Element(data) => {
                match IosDeviceLogBatch::decode(&data) {
                    Ok(batch) => {
                        if batch.entries.iter().any(Self::is_touch) {
                            touched.store(true, Ordering::Release);
                        }
                        ring.append_batch(&batch);
                    }
                    Err(error) => IosDeviceToolsLog::LOGS.debug(
                        "a log companion batch could not be decoded",
                        &[("device", LogValue::id(device_id.as_str())), ("error", LogValue::error(&error))],
                    ),
                }
                false
            }
            IosDeviceChannelEvent::Ended(failure) => {
                IosDeviceToolsLog::LOGS.debug(
                    "the log companion stream ended",
                    &[
                        ("device", LogValue::id(device_id.as_str())),
                        ("failure", LogValue::private(failure.as_ref().map_or("closed", |failure| failure.message()))),
                    ],
                );
                true
            }
            IosDeviceChannelEvent::Issue(detail) => {
                IosDeviceToolsLog::LOGS.debug("log companion channel issue", &[("detail", LogValue::private(detail))]);
                false
            }
        }
    }
}

impl IosDeviceDiagnosticsProvider {
    /// Runs the log companion of one physical device until `generations` (the Runtime's
    /// `session_generations` of that device) ends or the future is dropped. It creates no Session and
    /// holds no lease.
    pub async fn run_log_companion(&self, generations: EventStream<SessionGenerationEvent>) {
        IosDeviceLogCompanion::new(
            self.policy,
            IosDeviceLogCompanion::DEFAULT_FAILURE_COOLDOWN,
            IosDeviceLogCompanion::DEFAULT_IDLE,
            self.now.clone(),
        )
        .run(generations)
        .await;
    }
}

#[async_trait]
impl SessionGenerationCompanion for IosDeviceDiagnosticsProvider {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosDevice
    }

    async fn run_companion(&self, generations: EventStream<SessionGenerationEvent>) {
        self.run_log_companion(generations).await;
    }
}
