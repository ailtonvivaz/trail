//! Whether VoiceOver is on, on a physical iPhone or iPad, kept by push (no poll, no read per touch).
//!
//! The device posts the Darwin notification `com.apple.accessibility.cache.vot` once per VoiceOver
//! toggle; it carries no value. This reads `getvoiceover` once on first use, then again only when
//! that notification arrives (through the generation's notification channel, the same one the
//! settings and inventory signals use). Trail's own switches write through `record`.
//!
//! Lives in the connection's attachments, so it ends with the generation. The channel opens before
//! the first read (a toggle between them is not lost). When the channel ends (the generation went
//! away) the answer becomes unknown: the next use opens the channel again and reads once. A channel
//! that cannot open is logged and the answer is read from the device on every use instead of cached,
//! since nothing would tell it went stale.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use tokio::runtime::Handle;
use trail_base::EventStream;
use trail_ios_device_contracts::{
    IosDeviceChannel, IosDeviceChannelEvent, IosDeviceChannelEventHandler, IosDeviceConfigurationActions,
    IosDeviceServiceFailure, IosDeviceStateToolsConnection,
};
use trail_ios_shared::IosSignalBroadcast;
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Ios, "voiceover-observation");

pub type IosDeviceVoiceOverRead =
    Arc<dyn Fn() -> BoxFuture<'static, Result<bool, IosDeviceServiceFailure>> + Send + Sync>;
pub type IosDeviceVoiceOverOpen = Arc<
    dyn Fn(
            IosDeviceChannelEventHandler,
        ) -> BoxFuture<'static, Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure>>
        + Send
        + Sync,
>;

type Work = Shared<BoxFuture<'static, ()>>;

#[derive(Default)]
struct State {
    known: Option<bool>,
    channel: Option<Arc<dyn IosDeviceChannel>>,
    opening: Option<Work>,
    channel_token: u64,
    refreshing: Option<Work>,
    /// A notification or a write arrived while a read ran: that read may be stale, read again.
    dirty: bool,
    closed: bool,
}

struct Inner {
    device: String,
    read: IosDeviceVoiceOverRead,
    open: IosDeviceVoiceOverOpen,
    state: Mutex<State>,
    signals: IosSignalBroadcast,
}

pub struct IosDeviceVoiceOverObservation {
    inner: Arc<Inner>,
}

/// A task everyone interested can wait on, which runs to its end whoever stops waiting.
fn shared_task(runtime: &Handle, future: impl Future<Output = ()> + Send + 'static) -> Work {
    // A task that was stopped with the runtime has nothing left to report.
    runtime.spawn(future).map(|_| ()).boxed().shared()
}

impl IosDeviceVoiceOverObservation {
    /// The Darwin notification the accessibility cache posts when VoiceOver is toggled.
    pub const NOTIFICATION_NAME: &'static str = "com.apple.accessibility.cache.vot";

    pub fn new(device: impl Into<String>, read: IosDeviceVoiceOverRead, open: IosDeviceVoiceOverOpen) -> Self {
        Self {
            inner: Arc::new(Inner {
                device: device.into(),
                read,
                open,
                state: Mutex::new(State::default()),
                signals: IosSignalBroadcast::new(),
            }),
        }
    }

    /// The observation of this connection's generation, created on first use over its device
    /// services (read `getvoiceover`, open the notification channel). Captures the services, not
    /// the connection: no cycle.
    pub fn attached(connection: &dyn IosDeviceStateToolsConnection) -> Arc<Self> {
        connection.attachments().value(|| {
            let services = connection.device_services();
            let read_services = services.clone();
            Self::new(
                connection.udid(),
                Arc::new(move || {
                    let services = read_services.clone();
                    async move { IosDeviceConfigurationActions::voice_over_enabled(&services?).await }.boxed()
                }),
                Arc::new(move |events| {
                    let services = services.clone();
                    async move { services?.open_notifications(&[Self::NOTIFICATION_NAME.to_owned()], events).await }
                        .boxed()
                }),
            )
        })
    }

    /// VoiceOver now: cached once the channel is open, read once otherwise. `None` when the read
    /// failed (logged, never an error: input must not fail for a courtesy read).
    pub async fn current(&self) -> Option<bool> {
        self.watch().await;
        let (watching, known) = {
            let state = self.inner.lock();
            (state.channel.is_some(), state.known)
        };
        if !watching {
            return self.inner.read_without_cache().await;
        }
        if known.is_some() {
            return known;
        }
        self.inner.refresh(&Handle::current(), false).await;
        self.inner.lock().known
    }

    /// Opens the notification channel when it is not open (first use, or after it ended). Safe to
    /// call often.
    pub async fn watch(&self) {
        let opening = {
            let mut state = self.inner.lock();
            if state.closed || state.channel.is_some() {
                None
            } else if let Some(opening) = &state.opening {
                Some(opening.clone())
            } else {
                let inner = self.inner.clone();
                let opening = shared_task(&Handle::current(), async move { inner.open_channel().await });
                state.opening = Some(opening.clone());
                Some(opening)
            }
        };
        if let Some(opening) = opening {
            opening.await;
        }
    }

    /// One signal after the answer changed (a notification, or a write that differs from what was
    /// known), and when the channel ended. Opens the channel. Finishes when the observation is
    /// closed.
    pub async fn changes(&self) -> EventStream<()> {
        self.watch().await;
        self.inner.signals.subscribe()
    }

    /// Write-through: Trail itself switched VoiceOver, or read it, so the answer is known without
    /// another read.
    pub fn record(&self, enabled: bool) {
        let changed = {
            let mut state = self.inner.lock();
            let old = state.known.replace(enabled);
            if state.refreshing.is_some() {
                state.dirty = true;
            }
            old.is_some_and(|old| old != enabled)
        };
        if changed {
            self.inner.signals.signal();
        }
    }

    /// Ends the channel and every `changes` stream. The connection's teardown calls it before the
    /// tunnel closes.
    pub async fn close(&self) {
        let channel = {
            let mut state = self.inner.lock();
            state.closed = true;
            state.known = None;
            state.channel.take()
        };
        self.inner.signals.finish();
        if let Some(channel) = channel {
            self.inner.close_channel(channel).await;
        }
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn close_channel(&self, channel: Arc<dyn IosDeviceChannel>) {
        if let Err(error) = channel.close().await {
            LOG.debug(
                "VoiceOver notification channel close failed",
                &[
                    ("device", LogValue::id(&self.device)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
    }

    async fn open_channel(self: Arc<Self>) {
        let token = {
            let mut state = self.lock();
            state.channel_token += 1;
            state.channel_token
        };
        let weak = Arc::downgrade(&self);
        // Events arrive on the generation's own thread, which runs no tasks itself.
        let runtime = Handle::current();
        let events: IosDeviceChannelEventHandler = Arc::new(move |event| {
            if let Some(inner) = weak.upgrade() {
                inner.handle(&runtime, event, token);
            }
        });
        let channel = match (self.open)(events).await {
            Ok(channel) => channel,
            Err(error) => {
                self.lock().opening = None;
                LOG.debug(
                    "VoiceOver notification channel could not open; reading the device on every use",
                    &[
                        ("device", LogValue::id(&self.device)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                return;
            }
        };
        let (kept, was_known) = {
            let mut state = self.lock();
            state.opening = None;
            if !state.closed {
                state.channel = Some(channel.clone());
            }
            (!state.closed, state.known.is_some())
        };
        if !kept {
            self.close_channel(channel).await;
            return;
        }
        // What was known before the channel existed may have changed unseen: read it again. The
        // read compares with what was known and signals a change, so nothing is lost while the
        // channel was opening.
        if was_known {
            drop(self.refresh(&Handle::current(), true));
        }
    }

    fn handle(self: &Arc<Self>, runtime: &Handle, event: IosDeviceChannelEvent, token: u64) {
        match event {
            // The notification carries no value (and only one name is subscribed): read VoiceOver
            // once.
            IosDeviceChannelEvent::Element(_) => drop(self.refresh(runtime, true)),
            IosDeviceChannelEvent::Ended(failure) => {
                {
                    let mut state = self.lock();
                    if state.channel_token != token || state.closed {
                        return;
                    }
                    state.channel = None;
                    state.known = None;
                }
                match failure {
                    Some(failure) => LOG.debug(
                        "VoiceOver notification channel ended with a failure; unknown until the next use",
                        &[
                            ("device", LogValue::id(&self.device)),
                            ("error.type", LogValue::error_type(&failure)),
                            ("error", LogValue::error(&failure)),
                        ],
                    ),
                    None => LOG.debug(
                        "VoiceOver notification channel ended; unknown until the next use",
                        &[("device", LogValue::id(&self.device))],
                    ),
                }
                self.signals.signal();
            }
            IosDeviceChannelEvent::Issue(description) => LOG.debug(
                "VoiceOver notification event not understood",
                &[("device", LogValue::id(&self.device)), ("detail", LogValue::private(description))],
            ),
        }
    }

    /// The one read in flight, started if none. `invalidate` marks it stale-able (a notification or
    /// write arrived), so it reads again when it ends; a plain caller just joins it.
    fn refresh(self: &Arc<Self>, runtime: &Handle, invalidate: bool) -> Work {
        let mut state = self.lock();
        if let Some(refreshing) = &state.refreshing {
            let refreshing = refreshing.clone();
            if invalidate {
                state.dirty = true;
            }
            return refreshing;
        }
        let inner = self.clone();
        let refreshing = shared_task(runtime, async move { inner.drain().await });
        state.refreshing = Some(refreshing.clone());
        refreshing
    }

    async fn drain(&self) {
        loop {
            self.lock().dirty = false;
            let outcome = self.read_without_cache().await;
            let changed = {
                let mut state = self.lock();
                if state.dirty && !state.closed {
                    continue;
                }
                // A failed read leaves nothing trustworthy: unknown, so the next use reads again.
                let old = std::mem::replace(&mut state.known, outcome);
                state.refreshing = None;
                old.is_some() && old != state.known
            };
            if changed {
                self.signals.signal();
            }
            return;
        }
    }

    async fn read_without_cache(&self) -> Option<bool> {
        match (self.read)().await {
            Ok(enabled) => Some(enabled),
            Err(error) => {
                LOG.debug(
                    "VoiceOver state could not be read",
                    &[
                        ("device", LogValue::id(&self.device)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                None
            }
        }
    }
}
