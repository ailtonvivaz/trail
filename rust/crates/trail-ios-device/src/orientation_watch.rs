//! How a physical iPhone is held, for its screen geometry.
//!
//! The iPhone does not report a turn by hand: `devicecontrol` answers the orientation only when
//! asked. So while somebody observes the screen geometry, the watch reads it every
//! `READ_INTERVAL` and signals a change; with nobody observing, it reads nothing. A last-resort
//! poll, declared in the daemon's observation poll exceptions (`ios_device_orientation`). A turn
//! Trail made itself is recorded at once, without waiting for the next read.
//!
//! The orientation kept is the last one that is not flat: lying face up, the device keeps the
//! interface where it was.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use futures_util::future::BoxFuture;
use trail_base::{Buffering, EventSender, EventStream, OwnedTask, SharedClock, event_stream, monotonic_deadline};
use trail_ios_device_contracts::{IosDeviceInputFailure, IosDeviceOrientationState};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::DevicePhysicalOrientation;

static LOG: Logger = Logger::new(Area::Ios, "device-orientation");

/// Reads how the device is held.
pub type IosDeviceOrientationRead =
    Arc<dyn Fn() -> BoxFuture<'static, Result<IosDeviceOrientationState, IosDeviceInputFailure>> + Send + Sync>;

#[derive(Default)]
struct State {
    known: Option<DevicePhysicalOrientation>,
    subscribers: HashMap<u64, EventSender<()>>,
    next_subscriber: u64,
    poll: Option<OwnedTask<()>>,
    finished: bool,
}

struct Inner {
    state: Mutex<State>,
    device_id: String,
    clock: SharedClock,
    interval: Duration,
    read: IosDeviceOrientationRead,
}

pub struct IosDeviceOrientationWatch {
    inner: Arc<Inner>,
}

impl IosDeviceOrientationWatch {
    pub const READ_INTERVAL: Duration = Duration::from_millis(500);

    pub fn new(device_id: impl Into<String>, clock: SharedClock, read: IosDeviceOrientationRead) -> Self {
        Self::with_interval(device_id, clock, Self::READ_INTERVAL, read)
    }

    pub fn with_interval(
        device_id: impl Into<String>,
        clock: SharedClock,
        interval: Duration,
        read: IosDeviceOrientationRead,
    ) -> Self {
        let inner = Inner { state: Mutex::default(), device_id: device_id.into(), clock, interval, read };
        Self { inner: Arc::new(inner) }
    }

    /// The orientation known now; the first call reads it once. `None` when it could not be read.
    pub async fn current(&self) -> Option<DevicePhysicalOrientation> {
        let known = self.inner.state().known;
        if known.is_some() {
            return known;
        }
        self.inner.read_once().await;
        self.inner.state().known
    }

    /// A turn Trail made (the device's answer to it).
    pub fn record(&self, orientation: DevicePhysicalOrientation) {
        self.inner.update(orientation);
    }

    /// A signal each time the orientation changes; reads run while at least one stream is open.
    pub fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            let mut state = self.inner.state();
            if state.finished {
                drop(state);
                sender.finish();
                return stream;
            }
            state.next_subscriber += 1;
            let id = state.next_subscriber;
            state.subscribers.insert(id, sender.clone());
            if state.poll.is_none() {
                state.poll = Some(OwnedTask::spawn(poll(Arc::downgrade(&self.inner))));
            }
            id
        };
        let inner = Arc::downgrade(&self.inner);
        sender.on_termination(move |_| {
            if let Some(inner) = inner.upgrade() {
                inner.unsubscribe(id);
            }
        });
        stream
    }

    pub fn finish(&self) {
        let (subscribers, poll) = {
            let mut state = self.inner.state();
            state.finished = true;
            (std::mem::take(&mut state.subscribers), state.poll.take())
        };
        drop(poll);
        for subscriber in subscribers.into_values() {
            subscriber.finish();
        }
    }
}

async fn poll(inner: Weak<Inner>) {
    if let Some(inner) = inner.upgrade() {
        LOG.debug(
            "physical device orientation poll started",
            &[
                ("device", LogValue::id(&inner.device_id)),
                ("pollException", LogValue::public("ios_device_orientation")),
            ],
        );
    }
    loop {
        let Some(strong) = inner.upgrade() else { return };
        strong.read_once().await;
        let deadline = monotonic_deadline(strong.interval, strong.clock.now());
        let clock = strong.clock.clone();
        drop(strong);
        clock.sleep_until(deadline).await;
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        // Every update leaves the state whole.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn unsubscribe(&self, id: u64) {
        // Dropped after the lock: dropping a sender touches its stream, dropping the task aborts it.
        let (removed, poll) = {
            let mut state = self.state();
            let removed = state.subscribers.remove(&id);
            let poll = if state.subscribers.is_empty() { state.poll.take() } else { None };
            (removed, poll)
        };
        drop(removed);
        drop(poll);
    }

    async fn read_once(&self) {
        match (self.read)().await {
            Ok(state) => self.update(state.non_flat_orientation),
            // The next read retries; a lost tunnel ends the Session on its own.
            Err(error) => LOG.debug(
                "physical device orientation read failed",
                &[
                    ("device", LogValue::id(&self.device_id)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            ),
        }
    }

    fn update(&self, orientation: DevicePhysicalOrientation) {
        use DevicePhysicalOrientation as Held;
        if matches!(orientation, Held::Unknown | Held::FaceUp | Held::FaceDown) {
            return;
        }
        let subscribers: Vec<_> = {
            let mut state = self.state();
            if state.known == Some(orientation) {
                return;
            }
            state.known = Some(orientation);
            // The first reading too: a geometry read before it carried no orientation.
            state.subscribers.values().cloned().collect()
        };
        for subscriber in subscribers {
            subscriber.send(());
        }
    }
}
