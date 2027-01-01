//! The one screen stream of a physical iPhone's Session connection.

mod events;
mod lifecycle;
mod takeover;

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use tokio::runtime::Handle;
use tokio::sync::{oneshot, watch};
use trail_base::{
    ContinuousRuntimeClock, DeviceId, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult,
};
use trail_ios_device_contracts::{
    IosDeviceAudioEventHandler, IosDeviceAudioStream, IosDeviceGeneration, IosDeviceMediaFailure, IosDeviceMediaMarker,
    IosDevicePixelSize, IosDeviceStream, IosDeviceStreamEventHandler,
};
use trail_ios_shared::IosSignalBroadcast;
use trail_runtime::{ScreenGeometry, ScreenStreamEpoch, SessionTeardownReport};
use trail_stream::{
    PlatformScreenStreamSubscription, ScreenStreamCodec, ScreenStreamEvent, ScreenStreamLimits, ScreenStreamTerminal,
};

use crate::hevc_configuration::IosDeviceHevcConfiguration;
use crate::mailbox::IosDeviceBoundedScreenStreamMailbox;

/// Builds the decoder configuration from VPS, SPS, PPS and the sender's visible size.
pub type IosDeviceHevcConfigure = Arc<
    dyn Fn(&[u8], &[u8], &[u8], Option<IosDevicePixelSize>) -> TrailResult<IosDeviceHevcConfiguration> + Send + Sync,
>;

pub type IosDeviceStreamOpening =
    Pin<Box<dyn Future<Output = Result<Arc<dyn IosDeviceStream>, IosDeviceMediaFailure>> + Send>>;

/// Told how long the device may drop off USB while it switches its USB configuration.
pub type IosDeviceUsbModeTransition = Arc<dyn Fn(Duration) + Send + Sync>;

/// Present on iOS earlier than 27 (no `displayservice`): captures upright frames over USB.
pub type IosDeviceCmioStreamOpener = Arc<dyn Fn(IosDeviceStreamEventHandler) -> IosDeviceStreamOpening + Send + Sync>;

/// The visible screen's geometry from lockdown; the chunks carry it, not the decoded (padded) size.
pub type IosDeviceScreenGeometryReader =
    Arc<dyn Fn() -> Pin<Box<dyn Future<Output = TrailResult<ScreenGeometry>> + Send>> + Send + Sync>;

/// One live monitor per USB screen stream, released when the stream closes.
pub type IosDeviceSoundMonitor = Arc<dyn Fn(&[u8]) + Send + Sync>;
pub type IosDeviceMonitorFactory = Arc<dyn Fn(&DeviceId) -> IosDeviceSoundMonitor + Send + Sync>;

pub struct IosDeviceScreenStreamHubOptions {
    pub cmio_monitor: Option<IosDeviceMonitorFactory>,
    pub clock: SharedClock,
    /// How long DisplayService outlives its last subscriber. A viewer that re-subscribes at
    /// once (a view rebuilt, a reconnect) keeps the same media session instead of a stop and a
    /// start on the iPhone, each of which flashes the screen-sharing indicator.
    pub idle_linger: Duration,
    /// How long a stalled stream waits for the keyframe it asked for before checking whether
    /// another client took the screen.
    pub takeover_grace: Duration,
    pub cmio_stream_opener: Option<IosDeviceCmioStreamOpener>,
    pub configure: IosDeviceHevcConfigure,
}

impl Default for IosDeviceScreenStreamHubOptions {
    fn default() -> Self {
        Self {
            clock: ContinuousRuntimeClock::shared(),
            idle_linger: Duration::from_secs(5),
            takeover_grace: Duration::from_millis(750),
            cmio_stream_opener: None,
            cmio_monitor: None,
            configure: Arc::new(IosDeviceHevcConfiguration::new),
        }
    }
}

#[derive(Clone)]
struct Configured {
    epoch: ScreenStreamEpoch,
    codec: ScreenStreamCodec,
    config_payload: bytes::Bytes,
    visible_pixels: IosDevicePixelSize,
    geometry: ScreenGeometry,
}

#[derive(Default)]
struct State {
    stopped: bool,
    terminal_error: Option<TrailError>,
    epoch_raw_value: u64,
    encoded_sequence: u64,
    configured: Option<Configured>,
    /// The visible screen, resolved before each open.
    screen: Option<ScreenGeometry>,
    /// The parameter sets changed and no keyframe has arrived since.
    awaiting_synchronization_point: bool,
    /// When the last keyframe request went out and no keyframe has arrived since; a request older
    /// than the retry interval is sent again (the PLI may have been lost).
    keyframe_requested_at: Option<u64>,
    mailboxes: HashMap<u64, Arc<IosDeviceBoundedScreenStreamMailbox>>,
    next_subscriber: u64,
    stream: Option<Arc<dyn IosDeviceStream>>,
    stream_session_id: Option<uuid::Uuid>,
    monitor: Option<IosDeviceSoundMonitor>,
    recording: Weak<crate::IosDeviceAudioSource>,
    /// The tail of the serialized open/close chain.
    lifecycle: Option<oneshot::Receiver<()>>,
    /// Pending idle-linger close after the last subscriber left; dropped as soon as a new
    /// subscriber joins so a stale linger never stops a reused stream.
    idle_close: Option<OwnedTask<()>>,
    shutdown: Option<watch::Receiver<Option<SessionTeardownReport>>>,
    /// The running check of a stall against the media server (another client took the screen?).
    takeover_check: Option<watch::Receiver<()>>,
    encoded_frame_count: u64,
    keyframe_count: u64,
    encoded_byte_count: u64,
}

/// Owns the one screen stream of a physical iPhone's Session connection and isolates each consumer
/// behind a bounded mailbox.
///
/// The device stream is opened on the first subscriber and closed (a confirmed stop on the device)
/// when the last one cancels: any media session holds the iPhone microphone, so the stream lives
/// only while the mirror is visible. Opening goes through admission
/// (`IosDeviceMirrorAdmission`). Every (re)open is a new epoch. Open and close are serialized, so a
/// subscriber arriving while the stream closes waits for it and then opens a new one.
///
/// Another client may take the screen (the iPhone sends the video only to its newest media
/// session): our stream goes silent, the library reports a stall, and the hub reads the media
/// server. When another client's stream runs there, the hub stops ours (freeing the microphone) and
/// ends its subscribers with `media_session_taken`, which does not reopen on its own; opening again
/// takes the screen back.
pub struct IosDeviceScreenStreamHub {
    generation: Arc<dyn IosDeviceGeneration>,
    device_id: DeviceId,
    marker: Arc<IosDeviceMediaMarker>,
    screen_geometry: IosDeviceScreenGeometryReader,
    options: IosDeviceScreenStreamHubOptions,
    /// Fires when an upright stream (CoreMediaIO) first reports or flips portrait/landscape.
    picture_orientation_signals: IosSignalBroadcast,
    runtime: Handle,
    state: Mutex<State>,
}

impl IosDeviceScreenStreamHub {
    /// How long the device keeps our media session when this daemon dies without stopping it.
    pub const DEVICE_SESSION_TIMEOUT: Duration = Duration::from_secs(30);

    /// A keyframe request still unanswered after this long is sent again.
    pub const KEYFRAME_RETRY_NANOSECONDS: u64 = 750_000_000;

    /// Must be called inside the async runtime, which runs the hub's work from then on.
    pub fn new(
        generation: Arc<dyn IosDeviceGeneration>,
        device_id: DeviceId,
        marker: Arc<IosDeviceMediaMarker>,
        screen_geometry: IosDeviceScreenGeometryReader,
        options: IosDeviceScreenStreamHubOptions,
    ) -> Arc<Self> {
        Arc::new(Self {
            generation,
            device_id,
            marker,
            screen_geometry,
            options,
            picture_orientation_signals: IosSignalBroadcast::new(),
            runtime: Handle::current(),
            state: Mutex::new(State::default()),
        })
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the fields consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether the video stream delivers frames already rotated upright (CoreMediaIO).
    pub fn frames_are_upright(&self) -> bool {
        self.options.cmio_stream_opener.is_some()
    }

    /// The latest configured picture size of the live stream, if any.
    pub fn current_visible_pixels(&self) -> Option<IosDevicePixelSize> {
        self.lock().configured.as_ref().map(|configured| configured.visible_pixels)
    }

    /// Signals when the upright stream's picture orientation (`width > height`) first arrives or
    /// flips.
    pub fn picture_orientation_changes(&self) -> EventStream<()> {
        self.picture_orientation_signals.subscribe()
    }

    /// PCM belongs to this screen stream. A recording borrows it without opening a second
    /// device stream or keeping this one alive after its video subscription ends.
    pub(crate) fn record_pcm(&self, source: &Arc<crate::IosDeviceAudioSource>) {
        self.lock().recording = Arc::downgrade(source);
    }

    pub(crate) fn has_muxed_sound(&self) -> bool {
        self.options.cmio_stream_opener.is_some()
    }

    pub async fn open_screen_stream(self: &Arc<Self>) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.open_screen_stream_bounded(
            ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS,
            ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES,
        )
        .await
    }

    pub async fn open_screen_stream_bounded(
        self: &Arc<Self>,
        maximum_chunks: usize,
        maximum_bytes: usize,
    ) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        let (identifier, mailbox) = {
            let mut state = self.lock();
            if state.stopped {
                return Err(closed_error(&state));
            }
            state.idle_close = None;
            let hub = Arc::downgrade(self);
            let mailbox = Arc::new(IosDeviceBoundedScreenStreamMailbox::with(
                None,
                maximum_chunks,
                maximum_bytes,
                Arc::new(move || {
                    if let Some(hub) = hub.upgrade() {
                        hub.request_keyframe();
                    }
                }),
            ));
            state.next_subscriber += 1;
            let identifier = state.next_subscriber;
            state.mailboxes.insert(identifier, mailbox.clone());
            (identifier, mailbox)
        };

        // A caller that stops waiting must not leave its mailbox holding the stream open.
        let mut pending = PendingSubscriber { hub: self, identifier, armed: true };
        let hub = self.clone();
        let opened = self.enqueue(async move { hub.ensure_open().await }).await;
        match opened {
            Ok(Ok(())) => {}
            Ok(Err(error)) => return Err(error),
            Err(_) => return Err(closed_error(&self.lock())),
        }
        pending.armed = false;
        // A late subscriber holds no configuration yet: it gets one, with the next keyframe. The
        // first one may already hold the open's configuration and keyframe: asking again would
        // throw them away.
        let epoch = self.lock().configured.as_ref().map(|configured| configured.epoch);
        if !epoch.is_some_and(|epoch| mailbox.has_synchronization_point(epoch)) {
            mailbox.request_keyframe();
        }
        let codec = if self.frames_are_upright() { ScreenStreamCodec::H264 } else { ScreenStreamCodec::Hevc };
        Ok(Arc::new(HubScreenStreamSubscription {
            codec,
            mailbox,
            hub: Arc::downgrade(self),
            identifier,
            cancelled: AtomicBool::new(false),
        }))
    }

    /// Stops the device's media stream immediately when no subscriber remains, waiting for the
    /// device to confirm so the iPhone microphone is released before returning. Leaves the stream
    /// untouched while any subscriber (such as a live mirror) is still attached.
    pub async fn close_stream_if_idle_now(self: &Arc<Self>) {
        self.lock().idle_close = None;
        let hub = self.clone();
        if self.enqueue(async move { hub.close_if_idle().await }).await.is_err() {
            lifecycle::log_abandoned_work();
        }
    }

    /// Adds the device's sound to the open device stream (its client session), for a recording with
    /// sound. The video is not restarted. Serialized with open and close, so the stream cannot
    /// close under the open. The sound ends with `Ended` if the device stream closes first
    /// (takeover, shutdown); the caller still closes it. Fails when no device stream is open, or
    /// the device refused.
    pub async fn open_audio(
        self: &Arc<Self>,
        events: IosDeviceAudioEventHandler,
    ) -> Result<Arc<dyn IosDeviceAudioStream>, IosDeviceMediaFailure> {
        let hub = self.clone();
        let opened = self.enqueue(async move {
            let stream = {
                let state = hub.lock();
                if state.stopped { None } else { state.stream.clone() }
            };
            match stream {
                Some(stream) => stream.open_audio(events).await,
                None => Err(IosDeviceMediaFailure::Other(
                    "The screen stream is not open, so no sound can join it.".to_owned(),
                )),
            }
        });
        opened.await.unwrap_or_else(|_| {
            Err(IosDeviceMediaFailure::Other("The screen stream is not open, so no sound can join it.".to_owned()))
        })
    }

    /// Ends every subscription and closes the device stream (a confirmed stop on the device).
    /// `resource_absence_proven` is `false` when the stop was not confirmed: the session may still
    /// run on the device until its timeout, and the orphan marker keeps it for the next open's
    /// cleanup.
    pub async fn shutdown(self: &Arc<Self>) -> SessionTeardownReport {
        let mut report = self.begin_shutdown(None);
        let finished = report.wait_for(Option::is_some).await.ok().and_then(|report| report.clone());
        finished.unwrap_or_else(lifecycle::unconfirmed_report)
    }
}

fn closed_error(state: &State) -> TrailError {
    state.terminal_error.clone().unwrap_or_else(|| {
        TrailError::new(TrailErrorCode::Cancelled, "The physical device screen stream hub is closed.")
    })
}

/// Removes a subscriber whose open failed or was abandoned.
struct PendingSubscriber<'a> {
    hub: &'a Arc<IosDeviceScreenStreamHub>,
    identifier: u64,
    armed: bool,
}

impl Drop for PendingSubscriber<'_> {
    fn drop(&mut self) {
        if self.armed {
            self.hub.remove_subscriber(self.identifier);
        }
    }
}

struct HubScreenStreamSubscription {
    codec: ScreenStreamCodec,
    mailbox: Arc<IosDeviceBoundedScreenStreamMailbox>,
    hub: Weak<IosDeviceScreenStreamHub>,
    identifier: u64,
    cancelled: AtomicBool,
}

#[async_trait]
impl PlatformScreenStreamSubscription for HubScreenStreamSubscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        self.mailbox.next().await
    }

    fn request_keyframe(&self) {
        self.mailbox.request_keyframe();
    }

    fn cancel(&self) {
        if !self.cancelled.swap(true, Ordering::SeqCst)
            && let Some(hub) = self.hub.upgrade()
        {
            hub.remove_subscriber(self.identifier);
        }
    }

    fn codec(&self) -> ScreenStreamCodec {
        self.codec
    }
}
