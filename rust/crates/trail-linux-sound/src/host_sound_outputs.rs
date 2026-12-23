use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use pulseaudio::protocol::{Command, ProtocolError, ServerInfo, SinkInfo, SubscriptionMask};
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{HostSoundOutputs, SoundOutputDevice};

use crate::connection::{Connection, connect};

static LOG: Logger = Logger::new(Area::Media, "sound-output");

/// Between attempts to reach a server that is not there or left.
const RETRY_TIME: Duration = Duration::from_secs(5);
/// How long the thread waits before it looks whether anyone still wants the outputs.
const CHECK_INTERVAL: Duration = Duration::from_secs(5);
/// Moving a volume slider sends many events: they are read as one.
const SETTLE_TIME: Duration = Duration::from_millis(100);
/// What PulseAudio offers when there is no output at all.
const NO_OUTPUT: &[u8] = b"auto_null";

#[derive(Debug, Default, Clone, PartialEq, Eq)]
struct Reading {
    outputs: Vec<SoundOutputDevice>,
    default_output: Option<String>,
}

impl Reading {
    fn new(sinks: &[SinkInfo], server: &ServerInfo) -> Self {
        let outputs: Vec<SoundOutputDevice> = sinks
            .iter()
            .filter(|sink| sink.name.as_bytes() != NO_OUTPUT)
            .map(|sink| {
                let id = sink.name.to_string_lossy().into_owned();
                let name = sink.description.as_ref().map(|name| name.to_string_lossy().into_owned());
                SoundOutputDevice { name: name.unwrap_or_else(|| id.clone()), id, is_shared: false }
            })
            .collect();
        let default_output = server.default_sink_name.as_ref().map(|name| name.to_string_lossy().into_owned());
        let default_output = default_output.filter(|id| outputs.iter().any(|output| output.id == *id));
        Self { outputs, default_output }
    }
}

#[derive(Default)]
struct Shared {
    reading: Mutex<Reading>,
    observers: Mutex<Vec<EventSender<()>>>,
}

fn lock<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every update leaves the value consistent.
    value.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Shared {
    fn update(&self, reading: Reading) {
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

/// The computer's outputs as its sound server names them, kept up to date by the server's events.
pub struct LinuxHostSoundOutputs {
    shared: Arc<Shared>,
}

impl LinuxHostSoundOutputs {
    pub fn start() -> Self {
        let shared = Arc::<Shared>::default();
        let watched = Arc::downgrade(&shared);
        let thread = std::thread::Builder::new().name("trail-sound-outputs".to_owned());
        if let Err(error) = thread.spawn(move || watch(&watched)) {
            LOG.error("Could not follow this computer's sound outputs", &[("error", LogValue::error(&error))]);
        }
        Self { shared }
    }
}

impl HostSoundOutputs for LinuxHostSoundOutputs {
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

fn watch(shared: &Weak<Shared>) {
    while shared.strong_count() > 0 {
        if let Err(error) = follow(shared) {
            LOG.debug("The sound server is not available now", &[("error", LogValue::error(&error))]);
        }
        let Some(shared) = shared.upgrade() else { return };
        shared.update(Reading::default());
        drop(shared);
        std::thread::sleep(RETRY_TIME);
    }
}

/// Returns when nobody wants the outputs any more.
fn follow(shared: &Weak<Shared>) -> Result<(), ProtocolError> {
    let mut events = Connection::open(connect()?)?;
    events.subscribe(SubscriptionMask::SINK | SubscriptionMask::SERVER)?;
    // Apart from the events, whose messages would come between a question and its answer.
    let mut questions = Connection::open(connect()?)?;
    loop {
        let sinks: Vec<SinkInfo> = questions.request(&Command::GetSinkInfoList)?;
        let server: ServerInfo = questions.request(&Command::GetServerInfo)?;
        let Some(shared_now) = shared.upgrade() else { return Ok(()) };
        shared_now.update(Reading::new(&sinks, &server));
        drop(shared_now);
        while events.next(CHECK_INTERVAL)?.is_none() {
            if shared.strong_count() == 0 {
                return Ok(());
            }
        }
        while events.next(SETTLE_TIME)?.is_some() {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sink(name: &std::ffi::CStr, description: Option<&std::ffi::CStr>) -> SinkInfo {
        SinkInfo { name: name.into(), description: description.map(Into::into), ..Default::default() }
    }

    #[test]
    fn an_output_has_its_description_and_the_stand_in_for_none_is_left_out() {
        let sinks =
            [sink(c"analog", Some(c"Speakers")), sink(c"hdmi", None), sink(c"auto_null", Some(c"Dummy Output"))];
        let server =
            |default: &std::ffi::CStr| ServerInfo { default_sink_name: Some(default.into()), ..Default::default() };
        let device = |id: &str, name: &str| SoundOutputDevice { id: id.into(), name: name.into(), is_shared: false };
        let outputs = vec![device("analog", "Speakers"), device("hdmi", "hdmi")];
        assert_eq!(
            Reading::new(&sinks, &server(c"analog")),
            Reading { outputs: outputs.clone(), default_output: Some("analog".into()) }
        );
        assert_eq!(Reading::new(&sinks, &server(c"auto_null")), Reading { outputs, default_output: None });
    }
}
