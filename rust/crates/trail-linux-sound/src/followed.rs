//! What the sound server offers, kept up to date by the server's events.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use pulseaudio::protocol::{ProtocolError, SubscriptionMask};
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_logging::{Area, LogValue, Logger};

use crate::connection::{Connection, connect};

static LOG: Logger = Logger::new(Area::Media, "sound-devices");

/// Between attempts to reach a server that is not there or left.
const RETRY_TIME: Duration = Duration::from_secs(5);
/// How long the thread waits before it looks whether anyone still wants the devices.
const CHECK_INTERVAL: Duration = Duration::from_secs(5);
/// Moving a volume slider sends many events: they are read as one.
const SETTLE_TIME: Duration = Duration::from_millis(100);

/// One reading of the server; its default is what a computer without one offers.
pub(crate) trait Reading: Clone + Default + PartialEq + Send + 'static {
    /// The events after which the reading may differ.
    const EVENTS: SubscriptionMask;

    fn read(server: &mut Connection) -> Result<Self, ProtocolError>;
}

#[derive(Default)]
struct Shared<R> {
    reading: Mutex<R>,
    observers: Mutex<Vec<EventSender<()>>>,
}

fn lock<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every update leaves the value consistent.
    value.lock().unwrap_or_else(PoisonError::into_inner)
}

impl<R: Reading> Shared<R> {
    fn update(&self, reading: R) {
        if std::mem::replace(&mut *lock(&self.reading), reading.clone()) == reading {
            return;
        }
        let mut observers = lock(&self.observers);
        observers.retain(|observer| !observer.is_terminated());
        observers.iter().for_each(|observer| {
            observer.send(());
        });
    }
}

pub(crate) struct Followed<R> {
    shared: Arc<Shared<R>>,
}

impl<R: Reading> Followed<R> {
    pub(crate) fn start() -> Self {
        let shared = Arc::<Shared<R>>::default();
        let watched = Arc::downgrade(&shared);
        let thread = std::thread::Builder::new().name("trail-sound-devices".to_owned());
        if let Err(error) = thread.spawn(move || watch(&watched)) {
            LOG.error("Could not follow this computer's sound devices", &[("error", LogValue::error(&error))]);
        }
        Self { shared }
    }

    pub(crate) fn current(&self) -> R {
        lock(&self.shared.reading).clone()
    }

    pub(crate) fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        // The devices may have arrived before this observer.
        sender.send(());
        lock(&self.shared.observers).push(sender);
        stream
    }
}

fn watch<R: Reading>(shared: &Weak<Shared<R>>) {
    while shared.strong_count() > 0 {
        if let Err(error) = follow(shared) {
            LOG.debug("The sound server is not available now", &[("error", LogValue::error(&error))]);
        }
        let Some(shared) = shared.upgrade() else { return };
        shared.update(R::default());
        drop(shared);
        std::thread::sleep(RETRY_TIME);
    }
}

/// Returns when nobody wants the devices any more.
fn follow<R: Reading>(shared: &Weak<Shared<R>>) -> Result<(), ProtocolError> {
    let mut events = Connection::open(connect()?)?;
    events.subscribe(R::EVENTS)?;
    // Apart from the events, whose messages would come between a question and its answer.
    let mut questions = Connection::open(connect()?)?;
    loop {
        let reading = R::read(&mut questions)?;
        let Some(shared_now) = shared.upgrade() else { return Ok(()) };
        shared_now.update(reading);
        drop(shared_now);
        while events.next(CHECK_INTERVAL)?.is_none() {
            if shared.strong_count() == 0 {
                return Ok(());
            }
        }
        while events.next(SETTLE_TIME)?.is_some() {}
    }
}
