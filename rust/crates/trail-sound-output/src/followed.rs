//! The computer's sound devices of one kind, kept up to date by the events of whatever has them.

use std::io;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_logging::LogValue;

use crate::LOG;

/// Between attempts to reach a sound system that is not there or left.
const RETRY_TIME: Duration = Duration::from_secs(5);
/// How long the thread waits before it looks whether anyone still wants the devices.
const CHECK_INTERVAL: Duration = Duration::from_secs(5);
/// Moving a volume slider sends many events: they are read as one.
const SETTLE_TIME: Duration = Duration::from_millis(100);

/// What a list reads: outputs or inputs. Its default is what a computer without any has.
pub trait SoundDeviceReading: Clone + Default + PartialEq + Send + 'static {}
impl<R: Clone + Default + PartialEq + Send + 'static> SoundDeviceReading for R {}

/// The system's list of devices, on the thread that opened it.
pub trait SoundDeviceList<R> {
    fn read(&mut self) -> io::Result<R>;
    /// Whether something about them changed within `wait`. An error is the end of the list.
    fn changed(&mut self, wait: Duration) -> io::Result<bool>;
}

type Open<R> = Box<dyn Fn() -> io::Result<Box<dyn SoundDeviceList<R>>> + Send>;

#[derive(Default)]
struct Shared<R> {
    reading: Mutex<R>,
    observers: Mutex<Vec<EventSender<()>>>,
}

fn lock<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every update leaves the value consistent.
    value.lock().unwrap_or_else(PoisonError::into_inner)
}

impl<R: SoundDeviceReading> Shared<R> {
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

pub struct FollowedSoundDevices<R> {
    shared: Arc<Shared<R>>,
}

impl<R: SoundDeviceReading> FollowedSoundDevices<R> {
    /// `open` runs on the thread that then follows the list, again whenever the list ended.
    pub fn start(open: impl Fn() -> io::Result<Box<dyn SoundDeviceList<R>>> + Send + 'static) -> Self {
        let shared = Arc::<Shared<R>>::default();
        let watched = Arc::downgrade(&shared);
        let open: Open<R> = Box::new(open);
        let thread = std::thread::Builder::new().name("trail-sound-devices".to_owned());
        if let Err(error) = thread.spawn(move || watch(&watched, &open)) {
            LOG.error("Could not follow this computer's sound devices", &[("error", LogValue::error(&error))]);
        }
        Self { shared }
    }

    pub(crate) fn current(&self) -> R {
        lock(&self.shared.reading).clone()
    }

    pub(crate) fn observe(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        // The devices may have arrived before this observer.
        sender.send(());
        lock(&self.shared.observers).push(sender);
        stream
    }
}

fn watch<R: SoundDeviceReading>(shared: &Weak<Shared<R>>, open: &Open<R>) {
    while shared.strong_count() > 0 {
        if let Err(error) = follow(shared, open) {
            LOG.debug("The computer's sound devices are not available now", &[("error", LogValue::error(&error))]);
        }
        let Some(shared) = shared.upgrade() else { return };
        shared.update(R::default());
        drop(shared);
        std::thread::sleep(RETRY_TIME);
    }
}

/// Returns when nobody wants the devices any more.
fn follow<R: SoundDeviceReading>(shared: &Weak<Shared<R>>, open: &Open<R>) -> io::Result<()> {
    let mut list = open()?;
    loop {
        let reading = list.read()?;
        let Some(shared_now) = shared.upgrade() else { return Ok(()) };
        shared_now.update(reading);
        drop(shared_now);
        while !list.changed(CHECK_INTERVAL)? {
            if shared.strong_count() == 0 {
                return Ok(());
            }
        }
        while list.changed(SETTLE_TIME)? {}
    }
}
