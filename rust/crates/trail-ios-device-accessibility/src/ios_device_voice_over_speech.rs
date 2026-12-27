//! What VoiceOver says and where its cursor is on a physical iPhone or iPad, read from the log of
//! the `vot` process (`os_trace_relay` filtered on the device by its pid). One per connection
//! generation (an attachment), closed in the connection's teardown. Nothing polls: the stream is
//! opened by `start` and pushes lines.
//!
//! This is only the source adapter: it finds `vot`, opens the stream, decodes each batch and feeds
//! the lines to the platform-neutral `VoiceOverLogJournal`, which the iOS Simulator reader feeds the
//! same way. The journal keeps the phrases, announcements, cursor, marks and origin; the process
//! list is read once per open.
//!
//! The lines carry the device's clock, which may be seconds away from this computer's. What the
//! reader hands out is in this computer's time, the one a video's timeline is in.
//!
//! The device does not end the stream when `vot` exits: it goes silent for good. So VoiceOver's
//! switch ends it here, and the next `start` opens the stream of the new `vot`. The device also keeps
//! a stream closed after its `vot` is gone (near 250 of them stop its log service), so Trail closes it
//! before it turns VoiceOver off (`release_before_off`), while `vot` still has lines to write.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use trail_base::{Buffering, EventStream, OwnedTask, event_stream};
use trail_ios_device_contracts::{
    IosDeviceChannel, IosDeviceChannelEvent, IosDeviceChannelEventHandler, IosDeviceLogBatch, IosDeviceLogLines,
    IosDeviceLogServices, IosDeviceServiceFailure, IosDeviceServices, IosDeviceStateToolsConnection,
};
use trail_ios_shared::{
    VoiceOverAnnouncement, VoiceOverCursor, VoiceOverLogEntry, VoiceOverLogJournal, VoiceOverPhrase,
    VoiceOverSpeechReading,
};
use trail_logging::{Area, LogValue, Logger};

use crate::IosDeviceVoiceOverObservation;

static LOG: Logger = Logger::new(Area::Ios, "voiceover-speech");

/// Why the VoiceOver speech and cursor reader cannot read the device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosDeviceVoiceOverSpeechFailureReason {
    /// No `VoiceOverTouch.app/vot` process runs (VoiceOver is off, or just toggled).
    VotNotRunning,
    /// The process list or the log stream could not be read or opened.
    StreamFailed(String),
    /// Lines carry the VoiceOver markers but none matched what this reader knows: the device's
    /// format changed.
    FormatUnknown,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosDeviceVoiceOverSpeechFailure {
    pub reason: IosDeviceVoiceOverSpeechFailureReason,
}

impl IosDeviceVoiceOverSpeechFailure {
    pub fn new(reason: IosDeviceVoiceOverSpeechFailureReason) -> Self {
        Self { reason }
    }
}

impl fmt::Display for IosDeviceVoiceOverSpeechFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.reason {
            IosDeviceVoiceOverSpeechFailureReason::VotNotRunning => {
                f.write_str("VoiceOver is not running on the device (no vot process).")
            }
            IosDeviceVoiceOverSpeechFailureReason::StreamFailed(detail) => {
                write!(f, "The VoiceOver log stream failed: {detail}")
            }
            IosDeviceVoiceOverSpeechFailureReason::FormatUnknown => {
                f.write_str("The device's VoiceOver log format is not one this version reads.")
            }
        }
    }
}

impl std::error::Error for IosDeviceVoiceOverSpeechFailure {}

pub type IosDeviceVoiceOverServices =
    Arc<dyn Fn() -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> + Send + Sync>;
pub type IosDeviceVoiceOverLogs =
    Arc<dyn Fn() -> Result<Arc<dyn IosDeviceLogServices>, IosDeviceServiceFailure> + Send + Sync>;

/// This computer's wall clock.
pub type IosDeviceVoiceOverClock = Arc<dyn Fn() -> SystemTime + Send + Sync>;

/// One signal every time VoiceOver was switched on or off, or whether it is on became unknown.
pub type IosDeviceVoiceOverSwitches = Arc<dyn Fn() -> BoxFuture<'static, EventStream<()>> + Send + Sync>;

type Opening = Shared<BoxFuture<'static, Result<(), IosDeviceVoiceOverSpeechFailure>>>;

#[derive(Default)]
struct State {
    channel: Option<Arc<dyn IosDeviceChannel>>,
    consumer: Option<OwnedTask<()>>,
    /// Ends the stream when VoiceOver is switched.
    switch_watch: Option<OwnedTask<()>>,
    opening: Option<Opening>,
    stream_token: u64,
    device_clock: DeviceClock,
    closed: bool,
}

struct Inner {
    device: String,
    services: IosDeviceVoiceOverServices,
    logs: IosDeviceVoiceOverLogs,
    switches: IosDeviceVoiceOverSwitches,
    clock: IosDeviceVoiceOverClock,
    /// What the stream said; shared with the simulator's reader.
    journal: VoiceOverLogJournal,
    state: Mutex<State>,
}

pub struct IosDeviceVoiceOverSpeech {
    inner: Arc<Inner>,
}

impl IosDeviceVoiceOverSpeech {
    /// The executable suffix of VoiceOver's process.
    pub const VOT_EXECUTABLE_SUFFIX: &'static str = "VoiceOverTouch.app/vot";

    pub fn new(
        device: impl Into<String>,
        services: IosDeviceVoiceOverServices,
        logs: IosDeviceVoiceOverLogs,
        switches: IosDeviceVoiceOverSwitches,
        clock: IosDeviceVoiceOverClock,
    ) -> Self {
        let device = device.into();
        Self {
            inner: Arc::new(Inner {
                journal: VoiceOverLogJournal::new(device.clone()),
                device,
                services,
                logs,
                switches,
                clock,
                state: Mutex::new(State::default()),
            }),
        }
    }

    /// The reader of this connection's generation, created on first use over its device and log
    /// services. Captures the services, not the connection: no cycle.
    pub fn attached(connection: &dyn IosDeviceStateToolsConnection) -> Arc<Self> {
        let observation = IosDeviceVoiceOverObservation::attached(connection);
        connection.attachments().value(|| {
            let services = connection.device_services();
            let logs = connection.log_services();
            Self::new(
                connection.udid(),
                Arc::new(move || services.clone()),
                Arc::new(move || logs.clone()),
                Arc::new(move || {
                    let observation = observation.clone();
                    async move { observation.changes().await }.boxed()
                }),
                Arc::new(SystemTime::now),
            )
        })
    }

    /// Makes sure the `vot` log stream is open (idempotent; joins an open in progress). Call it only
    /// with VoiceOver on.
    pub async fn start(&self) -> Result<(), IosDeviceVoiceOverSpeechFailure> {
        if self.inner.journal.is_format_unknown() {
            return Err(IosDeviceVoiceOverSpeechFailure::new(IosDeviceVoiceOverSpeechFailureReason::FormatUnknown));
        }
        let opening = {
            let mut state = self.inner.lock();
            if state.closed || state.channel.is_some() {
                return Ok(());
            }
            match &state.opening {
                Some(opening) => opening.clone(),
                None => {
                    let inner = self.inner.clone();
                    // Its own task: a caller that goes away does not abandon the open.
                    let task = tokio::spawn(async move {
                        let outcome = inner.open_stream().await;
                        inner.lock().opening = None;
                        outcome
                    });
                    let opening = task
                        .map(|joined| {
                            joined.unwrap_or_else(|_| {
                                Err(IosDeviceVoiceOverSpeechFailure::new(
                                    IosDeviceVoiceOverSpeechFailureReason::StreamFailed("cancelled".into()),
                                ))
                            })
                        })
                        .boxed()
                        .shared();
                    state.opening = Some(opening.clone());
                    opening
                }
            }
        };
        opening.await
    }

    /// The phrases after `mark` (all kept ones for `None`) and the mark to read from next (the
    /// largest issued; `mark` itself when nothing is newer).
    pub fn speech(&self, mark: Option<u64>) -> (Vec<VoiceOverPhrase>, u64) {
        let (mut phrases, next) = self.inner.journal.speech(mark);
        let clock = self.inner.lock().device_clock;
        for phrase in &mut phrases {
            phrase.time = clock.host_time(phrase.time);
            phrase.started_at = phrase.started_at.map(|time| clock.host_time(time));
            phrase.ended_at = phrase.ended_at.map(|time| clock.host_time(time));
        }
        (phrases, next)
    }

    /// The announcements apps posted after `mark` (all kept ones for `None`) and the mark to read
    /// from next; the same meaning as `speech`, with its own marks.
    pub fn announcements(&self, mark: Option<u64>) -> (Vec<VoiceOverAnnouncement>, u64) {
        let (mut announcements, next) = self.inner.journal.announcements(mark);
        let clock = self.inner.lock().device_clock;
        for announcement in &mut announcements {
            announcement.time = clock.host_time(announcement.time);
        }
        (announcements, next)
    }

    /// The last element VoiceOver focused since the stream opened; `None` when none was seen.
    pub fn cursor(&self) -> Option<VoiceOverCursor> {
        let mut cursor = self.inner.journal.cursor()?;
        cursor.time = self.inner.lock().device_clock.host_time(cursor.time);
        Some(cursor)
    }

    /// One signal per phrase batch, announcement or new cursor, and when the stream ended. Finishes
    /// on `close`.
    pub fn changes(&self) -> EventStream<()> {
        self.inner.journal.changes()
    }

    /// Closes the log stream while its `vot` still runs: called before Trail turns VoiceOver off. The
    /// switch then ends what the reader keeps, as when the person turns it off.
    pub async fn release_before_off(&self) {
        let opening = self.inner.lock().opening.clone();
        if let Some(opening) = opening {
            // Opened or not, it is no longer on its way; the caller of `start` has the failure.
            let _ = opening.await;
        }
        let channel = self.inner.lock().channel.take();
        if let Some(channel) = channel {
            self.inner.close_channel(channel, "VoiceOver is about to be turned off").await;
        }
    }

    /// Ends the stream and every `changes` stream. The connection's teardown calls it before the
    /// tunnel closes.
    pub async fn close(&self) {
        let (tasks, channel) = {
            let mut state = self.inner.lock();
            state.closed = true;
            ((state.consumer.take(), state.switch_watch.take()), state.channel.take())
        };
        drop(tasks);
        self.inner.journal.finish();
        if let Some(channel) = channel {
            self.inner.close_channel(channel, "the reader closed").await;
        }
    }
}

#[async_trait]
impl VoiceOverSpeechReading for IosDeviceVoiceOverSpeech {
    async fn speech(&self, mark: Option<u64>) -> (Vec<VoiceOverPhrase>, u64) {
        Self::speech(self, mark)
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn stream_failed(error: &IosDeviceServiceFailure) -> IosDeviceVoiceOverSpeechFailure {
        IosDeviceVoiceOverSpeechFailure::new(IosDeviceVoiceOverSpeechFailureReason::StreamFailed(
            error.message().to_owned(),
        ))
    }

    async fn open_stream(self: &Arc<Self>) -> Result<(), IosDeviceVoiceOverSpeechFailure> {
        // Before `vot` is looked up: a switch from here on makes the process found the wrong one.
        let mut switches = (self.switches)().await;
        let listed = async {
            let processes = (self.services)()?.running_processes().await?;
            Ok::<_, IosDeviceServiceFailure>((processes, (self.logs)()?))
        };
        let (processes, logs) = listed.await.map_err(|error| {
            LOG.debug(
                "VoiceOver speech reader could not list the device processes",
                &[
                    ("device", LogValue::id(&self.device)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
            Self::stream_failed(&error)
        })?;
        let Some(vot) = processes.iter().find(|process| {
            process
                .executable
                .as_deref()
                .is_some_and(|path| path.ends_with(IosDeviceVoiceOverSpeech::VOT_EXECUTABLE_SUFFIX))
        }) else {
            LOG.debug("VoiceOver speech reader found no vot process", &[("device", LogValue::id(&self.device))]);
            return Err(IosDeviceVoiceOverSpeechFailure::new(IosDeviceVoiceOverSpeechFailureReason::VotNotRunning));
        };
        let token = {
            let mut state = self.lock();
            state.stream_token += 1;
            state.stream_token
        };
        // The callback runs on the generation's thread and must not block: it only queues, in order,
        // for the consumer.
        let (sender, mut stream) = event_stream(Buffering::Unbounded);
        let clock = self.clock.clone();
        let events: IosDeviceChannelEventHandler = Arc::new(move |event| {
            let ended = matches!(event, IosDeviceChannelEvent::Ended(_));
            sender.send((clock(), event));
            if ended {
                sender.finish();
            }
        });
        // What VoiceOver says comes in debug lines.
        let opened = logs.open_log_stream(Some(vot.pid), IosDeviceLogLines::All, events).await.map_err(|error| {
            LOG.debug(
                "VoiceOver speech reader could not open the vot log stream",
                &[
                    ("device", LogValue::id(&self.device)),
                    ("pid", LogValue::public(vot.pid)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
            Self::stream_failed(&error)
        })?;
        let closed = {
            let mut state = self.lock();
            if !state.closed {
                state.channel = Some(opened.clone());
                let inner: Weak<Self> = Arc::downgrade(self);
                state.consumer = Some(OwnedTask::spawn(async move {
                    while let Some((arrived, event)) = stream.next().await {
                        let Some(inner) = inner.upgrade() else { return };
                        inner.ingest(event, arrived, token).await;
                    }
                }));
                let inner = Arc::downgrade(self);
                state.switch_watch = Some(OwnedTask::spawn(async move {
                    if switches.next().await.is_some()
                        && let Some(inner) = inner.upgrade()
                    {
                        inner.end_after_switch(token).await;
                    }
                }));
            }
            state.closed
        };
        if closed {
            self.close_channel(opened, "the reader closed while opening").await;
        }
        Ok(())
    }

    /// VoiceOver was switched, so the `vot` this stream reads is gone.
    async fn end_after_switch(&self, token: u64) {
        let (consumer, watch, channel) = {
            let mut state = self.lock();
            if token != state.stream_token || state.closed {
                return;
            }
            // What the old stream still delivers is ignored.
            state.stream_token += 1;
            (state.consumer.take(), state.switch_watch.take(), state.channel.take())
        };
        LOG.debug(
            "VoiceOver was switched; the next start opens the log stream again",
            &[("device", LogValue::id(&self.device))],
        );
        drop(consumer);
        self.journal.source_ended();
        if let Some(channel) = channel {
            self.close_channel(channel, "VoiceOver was switched").await;
        }
        // Dropped last: it stops the task this runs on.
        drop(watch);
    }

    async fn ingest(&self, event: IosDeviceChannelEvent, arrived: SystemTime, token: u64) {
        {
            let state = self.lock();
            if token != state.stream_token || state.closed {
                return;
            }
        }
        match event {
            IosDeviceChannelEvent::Element(data) => match IosDeviceLogBatch::decode(&data) {
                Ok(batch) => {
                    if batch.dropped > 0 {
                        LOG.debug(
                            "VoiceOver speech reader lost log entries",
                            &[("device", LogValue::id(&self.device)), ("dropped", LogValue::public(batch.dropped))],
                        );
                    }
                    // Before the lines: whoever reads what they say finds it in this computer's time.
                    if let Some(newest) = batch.entries.iter().map(|entry| entry.timestamp_micros).max() {
                        self.lock().device_clock.observe(token, newest, arrived);
                    }
                    self.apply(batch).await;
                }
                Err(error) => LOG.debug(
                    "VoiceOver speech reader could not decode a log batch",
                    &[
                        ("device", LogValue::id(&self.device)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                ),
            },
            IosDeviceChannelEvent::Ended(reason) => {
                LOG.debug(
                    "VoiceOver log stream ended; the next start reopens it",
                    &[
                        ("device", LogValue::id(&self.device)),
                        ("failure", LogValue::private(reason.as_ref().map_or("closed", |failure| failure.message()))),
                    ],
                );
                // This runs on the consumer itself: its handle is dropped only once all is said.
                let consumer = {
                    let mut state = self.lock();
                    state.channel = None;
                    state.switch_watch = None;
                    state.consumer.take()
                };
                self.journal.source_ended();
                drop(consumer);
            }
            IosDeviceChannelEvent::Issue(description) => LOG.debug(
                "VoiceOver log stream event not understood",
                &[("device", LogValue::id(&self.device)), ("detail", LogValue::private(description))],
            ),
        }
    }

    async fn apply(&self, batch: IosDeviceLogBatch) {
        let entries: Vec<VoiceOverLogEntry> = batch
            .entries
            .into_iter()
            .map(|entry| VoiceOverLogEntry::new(entry.message, time_of(entry.timestamp_micros)))
            .collect();
        self.journal.ingest(&entries);
        if !self.journal.is_format_unknown() {
            return;
        }
        let (consumer, channel) = {
            let mut state = self.lock();
            match state.channel.take() {
                Some(channel) => {
                    state.switch_watch = None;
                    (state.consumer.take(), Some(channel))
                }
                None => (None, None),
            }
        };
        if let Some(channel) = channel {
            self.close_channel(channel, "the log format is unknown").await;
        }
        // Dropped after the close: it stops the task this runs on.
        drop(consumer);
    }

    async fn close_channel(&self, channel: Arc<dyn IosDeviceChannel>, why: &'static str) {
        if let Err(error) = channel.close().await {
            LOG.debug(
                "VoiceOver log channel close failed",
                &[
                    ("device", LogValue::id(&self.device)),
                    ("why", LogValue::private(why)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
    }
}

/// How far the device's clock is ahead of this computer's, from the lines of one stream. A line
/// arrives some time after it was written, so the one that arrived fastest is the closest measure.
#[derive(Debug, Clone, Copy, Default)]
struct DeviceClock {
    stream: u64,
    ahead_micros: Option<i64>,
}

impl DeviceClock {
    fn observe(&mut self, stream: u64, written_micros: i64, arrived: SystemTime) {
        let Some(arrived) =
            arrived.duration_since(UNIX_EPOCH).ok().and_then(|span| i64::try_from(span.as_micros()).ok())
        else {
            return;
        };
        let ahead = written_micros.saturating_sub(arrived);
        // The device's clock may be set between two streams: each one measures again.
        let known = self.ahead_micros.filter(|_| self.stream == stream);
        *self = Self { stream, ahead_micros: Some(known.map_or(ahead, |known| known.max(ahead))) };
    }

    fn host_time(&self, time: SystemTime) -> SystemTime {
        let ahead = self.ahead_micros.unwrap_or(0);
        let span = Duration::from_micros(ahead.unsigned_abs());
        let moved = if ahead < 0 { time.checked_add(span) } else { time.checked_sub(span) };
        moved.unwrap_or(time)
    }
}

fn time_of(microseconds: i64) -> SystemTime {
    let span = Duration::from_micros(microseconds.unsigned_abs());
    let time = if microseconds < 0 { UNIX_EPOCH.checked_sub(span) } else { UNIX_EPOCH.checked_add(span) };
    time.unwrap_or(UNIX_EPOCH)
}
