//! One of the computer's outputs, for the shared player. One thread has the WASAPI stream; the sound
//! reaches it through a queue.
#![allow(unsafe_code)]

use std::collections::VecDeque;
use std::io::{self, ErrorKind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_logging::{Area, LogValue, Logger};
use trail_sound_output::{
    CHANNELS, FRAME, LEAD, OUTPUT_LAG, OpenSoundOutput, SoundOutputRequests, SoundOutputWriter, SoundPlayer,
};
use trail_windows::ComApartment;
use windows::Win32::Media::Audio::{IAudioClient, IAudioRenderClient};

use crate::endpoints::{Change, EndpointWatch, Endpoints, Flow};
use crate::event::Event;
use crate::stream;

static LOG: Logger = Logger::new(Area::Media, "sound-output");

/// How long a stop waits for the thread that has the stream to silence it.
const STOP_TIME: Duration = Duration::from_secs(1);

/// `output` is the ID of one of [`crate::host_sound_outputs`]; `None` follows the computer's current
/// output.
pub fn sound_player(output: Option<&str>) -> SoundPlayer {
    let output = output.map(str::to_owned);
    SoundPlayer::new(move || open(output.clone()))
}

fn open(output: Option<String>) -> io::Result<OpenSoundOutput> {
    let apartment = ComApartment::enter()?;
    let endpoints = Endpoints::open(Flow::Output)?;
    let shared = Arc::new(Shared {
        wake: Event::new()?,
        moved: AtomicBool::new(false),
        queue: Mutex::default(),
        ended: Condvar::new(),
    });
    let watch = if output.is_none() {
        let shared = shared.clone();
        Some(endpoints.watch(move |change| {
            if change == Change::Default {
                shared.moved.store(true, Ordering::Release);
                shared.wake.set();
            }
        })?)
    } else {
        None
    };
    let stream = Stream::open(&endpoints, output.as_deref(), &shared.wake)?;
    let requested = stream.size;
    shared.lock().promised = requested;
    let writer = Box::new(Writer { shared: shared.clone() });
    let requests = Requests { stream, _watch: watch, endpoints, output, shared, _apartment: apartment };
    Ok(OpenSoundOutput { writer, requests: Box::new(requests), requested })
}

struct Shared {
    wake: Event,
    /// The computer's current output is another one now.
    moved: AtomicBool,
    queue: Mutex<Queue>,
    ended: Condvar,
}

#[derive(Default)]
struct Queue {
    pcm: VecDeque<u8>,
    /// Bytes that were asked for and did not arrive yet.
    promised: usize,
    is_closed: bool,
    has_ended: bool,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Queue> {
        // Every update leaves the queue consistent.
        self.queue.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

struct Writer {
    shared: Arc<Shared>,
}

impl SoundOutputWriter for Writer {
    fn write(&mut self, pcm: &[u8]) -> io::Result<()> {
        let mut queue = self.shared.lock();
        queue.pcm.extend(pcm);
        queue.promised = queue.promised.saturating_sub(pcm.len());
        drop(queue);
        self.shared.wake.set();
        Ok(())
    }

    fn close(&mut self) {
        let mut queue = self.shared.lock();
        queue.is_closed = true;
        self.shared.wake.set();
        let waited = self.shared.ended.wait_timeout_while(queue, STOP_TIME, |queue| !queue.has_ended);
        if waited.unwrap_or_else(PoisonError::into_inner).1.timed_out() {
            LOG.debug("A device's sound took too long to stop", &[]);
        }
    }
}

/// The fields are dropped in order: the stream first, COM last.
struct Requests {
    stream: Stream,
    _watch: Option<EndpointWatch>,
    endpoints: Endpoints,
    output: Option<String>,
    shared: Arc<Shared>,
    _apartment: ComApartment,
}

impl SoundOutputRequests for Requests {
    fn next(&mut self, wait: Duration) -> io::Result<Option<usize>> {
        self.shared.wake.wait(wait)?;
        if self.shared.moved.swap(false, Ordering::AcqRel) {
            self.stream = Stream::open(&self.endpoints, self.output.as_deref(), &self.shared.wake)?;
        }
        let mut queue = self.shared.lock();
        if queue.is_closed {
            return Err(io::Error::new(ErrorKind::BrokenPipe, "the output was closed"));
        }
        let playing = self.stream.feed(&mut queue.pcm)?;
        let room = self.stream.size.saturating_sub(playing + queue.pcm.len() + queue.promised);
        queue.promised += room;
        Ok((room > 0).then_some(room))
    }
}

impl Drop for Requests {
    fn drop(&mut self) {
        self.stream.stop();
        self.shared.lock().has_ended = true;
        self.shared.ended.notify_all();
    }
}

struct Stream {
    client: IAudioClient,
    render: IAudioRenderClient,
    /// The sound it keeps, in bytes.
    size: usize,
    is_playing: bool,
}

impl Stream {
    fn open(endpoints: &Endpoints, output: Option<&str>, wake: &Event) -> windows::core::Result<Self> {
        let frames = OUTPUT_LAG / FRAME;
        let client = stream::open(&endpoints.device(output)?, u16::from(CHANNELS), frames, wake)?;
        // SAFETY: a stream that was just opened.
        unsafe {
            let size = (client.GetBufferSize()? as usize).min(frames) * FRAME;
            let render = client.GetService()?;
            Ok(Self { client, render, size, is_playing: false })
        }
    }

    /// Gives the device what it has room for and returns how much it has not played yet. It starts with
    /// [`LEAD`] in it, again after it ran out.
    fn feed(&mut self, pcm: &mut VecDeque<u8>) -> windows::core::Result<usize> {
        // SAFETY: a live stream. The device lends exactly the frames asked for, which are all written
        // before they are given back.
        unsafe {
            let mut playing = self.client.GetCurrentPadding()? as usize * FRAME;
            if self.is_playing && playing == 0 && pcm.is_empty() {
                self.client.Stop()?;
                self.is_playing = false;
            }
            let size = self.size.saturating_sub(playing).min(pcm.len()) / FRAME * FRAME;
            if size > 0 {
                let frames = (size / FRAME) as u32;
                let to = self.render.GetBuffer(frames)?;
                for (index, byte) in pcm.drain(..size).enumerate() {
                    to.add(index).write(byte);
                }
                self.render.ReleaseBuffer(frames, 0)?;
                playing += size;
            }
            if !self.is_playing && playing >= LEAD.min(self.size) {
                self.client.Start()?;
                self.is_playing = true;
            }
            Ok(playing)
        }
    }

    fn stop(&mut self) {
        // SAFETY: a live stream; stopping one that does not play is no error.
        if let Err(error) = unsafe { self.client.Stop() } {
            LOG.debug("The output was already gone", &[("error", LogValue::error(&error))]);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::time::Instant;

    use trail_android_tools::SoundPlaying;

    use super::*;

    /// With an output it plays silence; without one nothing is heard. Either way no call blocks the
    /// device's sound for long.
    #[test]
    fn a_player_takes_sound_and_stops_whatever_the_computer_has() {
        let player = sound_player(None);
        let started = Instant::now();
        for _ in 0..20 {
            player.play(&[0; 1_920]);
            std::thread::sleep(Duration::from_millis(10));
        }
        player.stop();
        assert!(started.elapsed() < Duration::from_secs(3));
    }

    #[test]
    fn an_output_that_is_not_there_is_an_error() {
        assert!(open(Some("none".into())).is_err());
    }
}
