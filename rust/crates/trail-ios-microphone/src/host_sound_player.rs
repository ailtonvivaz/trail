//! Plays live 48 kHz stereo signed 16-bit PCM on one of the Mac's outputs. Sound that arrives faster
//! than it plays is dropped, so what is heard stays close to the device. The Mac's output is open
//! only while there is something to play.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use dispatch2::{DispatchQueue, DispatchRetained, DispatchTime};
use trail_logging::{Area, LogValue, Logger};

use crate::native::SoundQueue;

static LOG: Logger = Logger::new(Area::Media, "sound-output");

const BYTES_PER_SECOND: usize = 48_000 * 4;
/// Waits for this much, 0.04 s, before it starts, so the first late packet is not a gap.
const LEAD: usize = BYTES_PER_SECOND * 4 / 100;
/// The most sound that may wait: 0.12 s.
const MAXIMUM_LAG: usize = BYTES_PER_SECOND * 12 / 100;
/// How long the output stays open without sound.
const IDLE_TIME: Duration = Duration::from_secs(2);

#[derive(Default)]
struct State {
    queue: Option<SoundQueue>,
    /// Counts the queues opened: a closed one's last buffers are not the next one's.
    generation: u64,
    /// Bytes handed to the Mac and not played yet.
    waiting: usize,
    running: bool,
    failed: bool,
    /// Counts the packets played: only the last one's idle check closes the output.
    packets: u64,
}

struct Inner {
    output: Option<String>,
    /// Only locked on `work`.
    state: Mutex<State>,
    work: DispatchRetained<DispatchQueue>,
    /// Where the Mac reports played buffers. Never `work`: closing an output there would wait for
    /// reports that are waiting for `work`, and the next output would never report any.
    reports: DispatchRetained<DispatchQueue>,
}

pub struct HostSoundPlayer {
    inner: Arc<Inner>,
}

impl HostSoundPlayer {
    /// `output` is a Core Audio device UID; `None` follows the Mac's current output.
    pub fn new(output: Option<String>) -> Self {
        Self {
            inner: Arc::new(Inner {
                output,
                state: Mutex::default(),
                work: DispatchQueue::new("trail.sound-output.player", None),
                reports: DispatchQueue::new("trail.sound-output.player.reports", None),
            }),
        }
    }

    pub fn play(&self, pcm: &[u8]) {
        let (inner, pcm) = (self.inner.clone(), pcm.to_vec());
        self.inner.work.exec_async(move || inner.enqueue(&pcm));
    }

    /// Releases the Mac's output. Nothing plays after it returns.
    pub fn stop(&self) {
        let inner = self.inner.clone();
        self.inner.work.exec_sync(move || {
            let mut state = inner.lock();
            state.failed = true;
            state.close();
        });
    }
}

impl State {
    fn close(&mut self) {
        self.queue = None;
        self.running = false;
        self.waiting = 0;
    }

    fn fail(&mut self, status: i32) {
        self.failed = true;
        LOG.error("Could not open the Mac's output for a device's sound", &[("status", LogValue::public(status))]);
    }
}

/// On `work`.
impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the state consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn enqueue(self: &Arc<Self>, pcm: &[u8]) {
        let mut state = self.lock();
        if pcm.is_empty() || !self.open(&mut state) || state.waiting >= MAXIMUM_LAG {
            return;
        }
        let ran_dry = state.running && state.waiting == 0;
        let Some(queue) = &state.queue else { return };
        if ran_dry {
            // It ran out of sound, and its clock went on: what comes now would count as late and
            // not be heard.
            queue.stop();
        }
        let enqueued = queue.enqueue(pcm);
        state.running &= !ran_dry;
        if let Err(status) = enqueued {
            return LOG.debug("Could not play a device's sound", &[("status", LogValue::public(status))]);
        }
        state.waiting += pcm.len();
        if !state.running && state.waiting >= LEAD {
            state.running = true;
            if let Some(Err(status)) = state.queue.as_ref().map(SoundQueue::start) {
                state.fail(status);
            }
        }
        self.close_when_idle(&mut state);
    }

    /// A while without sound from the device closes the Mac's output until it plays again.
    fn close_when_idle(self: &Arc<Self>, state: &mut State) {
        state.packets += 1;
        let (inner, last) = (Arc::downgrade(self), state.packets);
        let check = move || {
            let Some(inner) = Weak::upgrade(&inner) else { return };
            let mut state = inner.lock();
            if state.packets == last {
                state.close();
            }
        };
        let scheduled = DispatchTime::try_from(IDLE_TIME).ok().and_then(|when| self.work.after(when, check).ok());
        if scheduled.is_none() {
            LOG.debug("Could not schedule the end of a device's sound", &[]);
        }
    }

    /// Whether there is an output to play on, opening it when there is none.
    fn open(self: &Arc<Self>, state: &mut State) -> bool {
        if state.queue.is_some() || state.failed {
            return state.queue.is_some();
        }
        state.generation += 1;
        let (inner, generation) = (Arc::downgrade(self), state.generation);
        let played = move |size: usize| {
            let Some(inner) = Weak::upgrade(&inner) else { return };
            let work = inner.work.clone();
            work.exec_async(move || {
                let mut state = inner.lock();
                if state.generation == generation && state.queue.is_some() {
                    state.waiting = state.waiting.saturating_sub(size);
                }
            });
        };
        match SoundQueue::open(self.output.as_deref(), &self.reports, played) {
            Ok(queue) => state.queue = Some(queue),
            Err(status) => state.fail(status),
        }
        state.queue.is_some()
    }
}
