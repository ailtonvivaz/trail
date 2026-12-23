//! The computer's outputs, kept up to date by the events of whatever has them.

use std::io;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_logging::LogValue;
use trail_tools::{HostSoundOutputs, SoundOutputDevice};

use crate::LOG;

/// Between attempts to reach a sound system that is not there or left.
const RETRY_TIME: Duration = Duration::from_secs(5);
/// How long the thread waits before it looks whether anyone still wants the outputs.
const CHECK_INTERVAL: Duration = Duration::from_secs(5);
/// Moving a volume slider sends many events: they are read as one.
const SETTLE_TIME: Duration = Duration::from_millis(100);

/// The outputs at one moment.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct SoundOutputReading {
    pub outputs: Vec<SoundOutputDevice>,
    pub default_output: Option<String>,
}

impl SoundOutputReading {
    /// A default that is not one of the outputs is none.
    pub fn new(outputs: Vec<SoundOutputDevice>, default_output: Option<String>) -> Self {
        let default_output = default_output.filter(|id| outputs.iter().any(|output| output.id == *id));
        Self { outputs, default_output }
    }
}

/// The system's list of outputs, on the thread that opened it.
pub trait SoundOutputList {
    fn read(&mut self) -> io::Result<SoundOutputReading>;
    /// Whether something about them changed within `wait`. An error is the end of the list.
    fn changed(&mut self, wait: Duration) -> io::Result<bool>;
}

type Open = Box<dyn Fn() -> io::Result<Box<dyn SoundOutputList>> + Send>;

#[derive(Default)]
struct Shared {
    reading: Mutex<SoundOutputReading>,
    observers: Mutex<Vec<EventSender<()>>>,
}

fn lock<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every update leaves the value consistent.
    value.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Shared {
    fn update(&self, reading: SoundOutputReading) {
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

pub struct FollowedSoundOutputs {
    shared: Arc<Shared>,
}

impl FollowedSoundOutputs {
    /// `open` runs on the thread that then follows the list, again whenever the list ended.
    pub fn start(open: impl Fn() -> io::Result<Box<dyn SoundOutputList>> + Send + 'static) -> Self {
        let shared = Arc::<Shared>::default();
        let watched = Arc::downgrade(&shared);
        let open: Open = Box::new(open);
        let thread = std::thread::Builder::new().name("trail-sound-outputs".to_owned());
        if let Err(error) = thread.spawn(move || watch(&watched, &open)) {
            LOG.error("Could not follow this computer's sound outputs", &[("error", LogValue::error(&error))]);
        }
        Self { shared }
    }
}

impl HostSoundOutputs for FollowedSoundOutputs {
    fn outputs(&self) -> Vec<SoundOutputDevice> {
        lock(&self.shared.reading).outputs.clone()
    }

    fn default_output(&self) -> Option<String> {
        lock(&self.shared.reading).default_output.clone()
    }

    fn changes(&self) -> Option<EventStream<()>> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        // The outputs may have arrived before this observer.
        sender.send(());
        lock(&self.shared.observers).push(sender);
        Some(stream)
    }
}

fn watch(shared: &Weak<Shared>, open: &Open) {
    while shared.strong_count() > 0 {
        if let Err(error) = follow(shared, open) {
            LOG.debug("The computer's sound outputs are not available now", &[("error", LogValue::error(&error))]);
        }
        let Some(shared) = shared.upgrade() else { return };
        shared.update(SoundOutputReading::default());
        drop(shared);
        std::thread::sleep(RETRY_TIME);
    }
}

/// Returns when nobody wants the outputs any more.
fn follow(shared: &Weak<Shared>, open: &Open) -> io::Result<()> {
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

#[cfg(test)]
mod tests {
    use std::sync::mpsc;

    use super::*;

    struct List(mpsc::Receiver<SoundOutputReading>, SoundOutputReading);

    impl SoundOutputList for List {
        fn read(&mut self) -> io::Result<SoundOutputReading> {
            Ok(self.1.clone())
        }

        fn changed(&mut self, wait: Duration) -> io::Result<bool> {
            match self.0.recv_timeout(wait) {
                Ok(reading) => {
                    self.1 = reading;
                    Ok(true)
                }
                Err(mpsc::RecvTimeoutError::Timeout) => Ok(false),
                Err(error) => Err(io::Error::other(error)),
            }
        }
    }

    fn speakers() -> SoundOutputReading {
        let device = SoundOutputDevice { id: "1".into(), name: "Speakers".into(), is_shared: false };
        SoundOutputReading::new(vec![device], Some("1".into()))
    }

    #[test]
    fn a_default_that_is_not_an_output_is_none() {
        assert_eq!(speakers().default_output.as_deref(), Some("1"));
        assert_eq!(SoundOutputReading::new(speakers().outputs, Some("2".into())).default_output, None);
    }

    #[tokio::test]
    async fn an_observer_hears_each_change_and_the_end_of_the_list_leaves_none() {
        let (changes, received) = mpsc::channel();
        let received = Mutex::new(Some(received));
        let outputs = FollowedSoundOutputs::start(move || {
            let received = lock(&received).take().ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
            Ok(Box::new(List(received, SoundOutputReading::default())))
        });
        let mut changed = outputs.changes().unwrap();
        changed.next().await.unwrap();

        changes.send(speakers()).unwrap();
        changed.next().await.unwrap();
        assert_eq!((outputs.outputs(), outputs.default_output()), (speakers().outputs, Some("1".into())));

        drop(changes);
        changed.next().await.unwrap();
        assert_eq!((outputs.outputs(), outputs.default_output()), (vec![], None));
    }
}
