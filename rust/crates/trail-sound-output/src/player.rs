//! Plays live 48 kHz stereo signed 16-bit PCM on one of the computer's outputs. Sound that arrives
//! faster than it plays is dropped, so what is heard stays close to the device. The output is open
//! only while there is something to play.

use std::collections::VecDeque;
use std::io::{self, ErrorKind};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use trail_android_tools::SoundPlaying;
use trail_logging::LogValue;

use crate::LOG;

pub const SAMPLE_RATE: u32 = 48_000;
pub const CHANNELS: u8 = 2;
/// One sample of each channel.
pub const FRAME: usize = 4;
const BYTES_PER_SECOND: usize = SAMPLE_RATE as usize * FRAME;
/// The output waits for this much, 0.04 s, before it starts, so the first late packet is not a gap.
pub const LEAD: usize = BYTES_PER_SECOND * 4 / 100;
/// The sound the output keeps: 0.08 s.
pub const OUTPUT_LAG: usize = BYTES_PER_SECOND * 8 / 100;
/// The most sound that may wait here for the output to ask for it: 0.04 s.
const MAXIMUM_WAITING: usize = BYTES_PER_SECOND * 4 / 100;
/// How long the output stays open without sound.
const IDLE_TIME: Duration = Duration::from_secs(2);
/// An output that asks for nothing this long, with sound waiting, stopped playing it.
const STALL_TIME: Duration = Duration::from_secs(1);
const RETRY_TIME: Duration = Duration::from_secs(2);
const CHECK_INTERVAL: Duration = Duration::from_millis(250);

/// The side of an open output that takes the sound, from whoever has it.
pub trait SoundOutputWriter: Send {
    /// Takes `pcm`, which is never more than the output asked for.
    fn write(&mut self, pcm: &[u8]) -> io::Result<()>;
    /// Nothing plays after it returns, not even what the output still had.
    fn close(&mut self);
}

/// The side of an open output that says how much it takes, on the thread that opened it.
pub trait SoundOutputRequests {
    /// How many more bytes the output takes; `None` when it asks for nothing for `wait`. An error is
    /// the end of the output.
    fn next(&mut self, wait: Duration) -> io::Result<Option<usize>>;
}

pub struct OpenSoundOutput {
    pub writer: Box<dyn SoundOutputWriter>,
    pub requests: Box<dyn SoundOutputRequests>,
    /// Bytes the output takes at once.
    pub requested: usize,
}

type Open = Box<dyn Fn() -> io::Result<OpenSoundOutput> + Send + Sync>;

struct Output {
    writer: Box<dyn SoundOutputWriter>,
    /// Bytes the output asked for and did not get yet.
    requested: usize,
    asked_at: Instant,
}

#[derive(Default)]
struct State {
    waiting: VecDeque<u8>,
    output: Option<Output>,
    /// A thread has the output open, or is opening it.
    serving: bool,
    heard_at: Option<Instant>,
    retry_at: Option<Instant>,
    failed_before: bool,
    stopped: bool,
}

impl State {
    /// Gives the output what it asked for, as far as there is sound.
    fn hand_over(&mut self) -> io::Result<()> {
        let Some(output) = &mut self.output else { return Ok(()) };
        let size = output.requested.min(self.waiting.len()) / FRAME * FRAME;
        if size == 0 {
            return Ok(());
        }
        let pcm: Vec<u8> = self.waiting.drain(..size).collect();
        output.requested -= size;
        output.writer.write(&pcm)
    }

    fn close(&mut self) {
        if let Some(mut output) = self.output.take() {
            output.writer.close();
        }
        self.waiting.clear();
    }
}

struct Inner {
    open: Open,
    state: Mutex<State>,
}

pub struct SoundPlayer {
    inner: Arc<Inner>,
}

impl SoundPlayer {
    /// `open` runs on the thread that then serves the output.
    pub fn new(open: impl Fn() -> io::Result<OpenSoundOutput> + Send + Sync + 'static) -> Self {
        Self { inner: Arc::new(Inner { open: Box::new(open), state: Mutex::default() }) }
    }
}

impl SoundPlaying for SoundPlayer {
    fn play(&self, pcm: &[u8]) {
        let mut state = self.inner.lock();
        if state.stopped || pcm.is_empty() {
            return;
        }
        let now = Instant::now();
        state.heard_at = Some(now);
        if !state.serving {
            if state.retry_at.is_some_and(|retry| now < retry) {
                return;
            }
            let inner = self.inner.clone();
            let thread = std::thread::Builder::new().name("trail-sound-output".to_owned());
            match thread.spawn(move || inner.serve()) {
                Ok(_) => state.serving = true,
                Err(error) => {
                    state.retry_at = Some(now + RETRY_TIME);
                    return LOG.error("Could not start a device's sound", &[("error", LogValue::error(&error))]);
                }
            }
        }
        if state.waiting.len() < MAXIMUM_WAITING {
            state.waiting.extend(pcm);
        }
        if let Err(error) = state.hand_over() {
            LOG.debug("Could not play a device's sound", &[("error", LogValue::error(&error))]);
            // Its thread sees the end and lets the next sound open it again.
            state.close();
        }
    }

    fn stop(&self) {
        let mut state = self.inner.lock();
        state.stopped = true;
        state.close();
    }
}

impl Drop for SoundPlayer {
    fn drop(&mut self) {
        self.stop();
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the state consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps the output open until there is no more sound for it.
    fn serve(&self) {
        let ended = self.play_until_idle();
        let mut state = self.lock();
        state.close();
        state.serving = false;
        let Err(error) = ended else { return state.failed_before = false };
        if state.stopped {
            return;
        }
        state.retry_at = Some(Instant::now() + RETRY_TIME);
        let fields = [("error", LogValue::error(&error))];
        if std::mem::replace(&mut state.failed_before, true) {
            LOG.debug("The output for a device's sound is still not available", &fields);
        } else {
            LOG.error("Could not play a device's sound on this computer's output", &fields);
        }
    }

    fn play_until_idle(&self) -> io::Result<()> {
        let OpenSoundOutput { writer, mut requests, requested } = (self.open)()?;
        {
            let mut state = self.lock();
            state.output = Some(Output { writer, requested, asked_at: Instant::now() });
            if state.stopped {
                return Ok(());
            }
            state.hand_over()?;
        }
        loop {
            let asked = requests.next(CHECK_INTERVAL)?;
            let mut state = self.lock();
            if state.stopped || state.heard_at.is_none_or(|heard| heard.elapsed() > IDLE_TIME) {
                return Ok(());
            }
            if let Some(asked) = asked {
                if let Some(output) = &mut state.output {
                    output.requested += asked;
                    output.asked_at = Instant::now();
                }
                state.hand_over()?;
            }
            let is_stalled = state.waiting.len() >= MAXIMUM_WAITING
                && state.output.as_ref().is_none_or(|output| output.asked_at.elapsed() > STALL_TIME);
            if is_stalled {
                return Err(io::Error::new(ErrorKind::TimedOut, "the output stopped playing"));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc;

    use super::*;

    const WAIT: Duration = Duration::from_secs(5);

    #[derive(Debug, PartialEq)]
    enum Heard {
        Opened,
        Sound(Vec<u8>),
        Closed,
    }

    struct Writer(mpsc::Sender<Heard>);

    impl SoundOutputWriter for Writer {
        fn write(&mut self, pcm: &[u8]) -> io::Result<()> {
            self.0.send(Heard::Sound(pcm.to_vec())).map_err(io::Error::other)
        }

        fn close(&mut self) {
            // The test may be over already.
            let _ = self.0.send(Heard::Closed);
        }
    }

    struct Requests(mpsc::Receiver<usize>);

    impl SoundOutputRequests for Requests {
        fn next(&mut self, wait: Duration) -> io::Result<Option<usize>> {
            match self.0.recv_timeout(wait) {
                Ok(asked) => Ok(Some(asked)),
                Err(mpsc::RecvTimeoutError::Timeout) => Ok(None),
                Err(error) => Err(io::Error::other(error)),
            }
        }
    }

    /// A player whose one output takes 8 bytes at once and then what the test asks for.
    fn player() -> (SoundPlayer, mpsc::Sender<usize>, mpsc::Receiver<Heard>) {
        let (ask, asked) = mpsc::channel();
        let (sounds, heard) = mpsc::channel();
        let asked = Mutex::new(Some(asked));
        let player = SoundPlayer::new(move || {
            let requests = asked.lock().unwrap().take().ok_or_else(|| io::Error::from(ErrorKind::NotFound))?;
            sounds.send(Heard::Opened).map_err(io::Error::other)?;
            let writer = Box::new(Writer(sounds.clone()));
            Ok(OpenSoundOutput { writer, requests: Box::new(Requests(requests)), requested: 8 })
        });
        (player, ask, heard)
    }

    #[test]
    fn an_output_gets_what_it_asks_for_until_the_player_stops() {
        let (player, ask, heard) = player();
        player.play(&[1; 16]);
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), Heard::Opened);
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), Heard::Sound(vec![1; 8]));
        // Never part of a frame.
        ask.send(6).unwrap();
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), Heard::Sound(vec![1; 4]));
        player.stop();
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), Heard::Closed);
        player.play(&[1; 16]);
        assert!(player.inner.lock().waiting.is_empty());
    }

    #[test]
    fn sound_the_output_does_not_take_is_dropped() {
        let (player, ask, heard) = player();
        player.play(&[1; 8]);
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), Heard::Opened);
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), Heard::Sound(vec![1; 8]));
        player.play(&vec![2; MAXIMUM_WAITING]);
        player.play(&[3; 8]);
        ask.send(MAXIMUM_WAITING + 8).unwrap();
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), Heard::Sound(vec![2; MAXIMUM_WAITING]));
    }
}
