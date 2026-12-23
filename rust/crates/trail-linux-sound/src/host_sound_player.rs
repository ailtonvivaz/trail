//! Plays live 48 kHz stereo signed 16-bit PCM on one of the computer's outputs. Sound that arrives
//! faster than it plays is dropped, so what is heard stays close to the device. The output is open
//! only while there is something to play.

use std::collections::VecDeque;
use std::ffi::CString;
use std::io::{self, ErrorKind, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use pulseaudio::protocol::{self, Command, ProtocolError};
use trail_android_tools::SoundPlaying;
use trail_logging::{Area, LogValue, Logger};

use crate::connection::{Connection, connect};

static LOG: Logger = Logger::new(Area::Media, "sound-output");

const FRAME: usize = 4;
const BYTES_PER_SECOND: usize = 48_000 * FRAME;
/// The server waits for this much, 0.04 s, before it starts, so the first late packet is not a gap.
const LEAD: usize = BYTES_PER_SECOND * 4 / 100;
/// The sound the server keeps: 0.08 s.
const SERVER_LAG: usize = BYTES_PER_SECOND * 8 / 100;
/// The most sound that may wait here for the server to ask for it: 0.04 s.
const MAXIMUM_WAITING: usize = BYTES_PER_SECOND * 4 / 100;
/// How long the output stays open without sound.
const IDLE_TIME: Duration = Duration::from_secs(2);
/// A server that asks for nothing this long, with sound waiting, stopped playing it.
const STALL_TIME: Duration = Duration::from_secs(1);
const RETRY_TIME: Duration = Duration::from_secs(2);
const CHECK_INTERVAL: Duration = Duration::from_millis(250);

type Connect = Box<dyn Fn() -> io::Result<UnixStream> + Send + Sync>;

struct Output {
    socket: UnixStream,
    channel: u32,
    /// Bytes the server asked for and did not get yet.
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
    /// Gives the server what it asked for, as far as there is sound.
    fn hand_over(&mut self) -> io::Result<()> {
        let Some(output) = &mut self.output else { return Ok(()) };
        let size = output.requested.min(self.waiting.len()) / FRAME * FRAME;
        if size == 0 {
            return Ok(());
        }
        let pcm: Vec<u8> = self.waiting.drain(..size).collect();
        let mut message = Vec::with_capacity(protocol::DESCRIPTOR_SIZE + size);
        protocol::write_memblock(&mut message, output.channel, &pcm, 0).map_err(io::Error::other)?;
        output.requested -= size;
        output.socket.write_all(&message)
    }

    fn close(&mut self) {
        if let Some(output) = self.output.take()
            && let Err(error) = output.socket.shutdown(Shutdown::Both)
        {
            LOG.debug("The sound server had already closed the output", &[("error", LogValue::error(&error))]);
        }
        self.waiting.clear();
    }
}

struct Inner {
    output: Option<CString>,
    connect: Connect,
    state: Mutex<State>,
}

pub struct LinuxSoundPlayer {
    inner: Arc<Inner>,
}

impl LinuxSoundPlayer {
    /// `output` is the ID of one of [`crate::LinuxHostSoundOutputs`]; `None` follows the computer's
    /// current output.
    pub fn new(output: Option<&str>) -> Self {
        Self::with_connection(output, Box::new(connect))
    }

    fn with_connection(output: Option<&str>, connect: Connect) -> Self {
        // An ID comes from the server's own names, which have no NUL.
        let output = output.and_then(|output| CString::new(output).ok());
        Self { inner: Arc::new(Inner { output, connect, state: Mutex::default() }) }
    }
}

impl SoundPlaying for LinuxSoundPlayer {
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

    /// The server drops what it still had when its client leaves.
    fn stop(&self) {
        let mut state = self.inner.lock();
        state.stopped = true;
        state.close();
    }
}

impl Drop for LinuxSoundPlayer {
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

    fn play_until_idle(&self) -> Result<(), ProtocolError> {
        let mut connection = Connection::open((self.connect)()?)?;
        let stream: protocol::CreatePlaybackStreamReply =
            connection.request(&Command::CreatePlaybackStream(self.stream()))?;
        {
            let mut state = self.lock();
            if state.stopped {
                return Ok(());
            }
            state.output = Some(Output {
                socket: connection.socket()?,
                channel: stream.channel,
                requested: stream.requested_bytes as usize,
                asked_at: Instant::now(),
            });
            state.hand_over()?;
        }
        loop {
            let said = connection.next(CHECK_INTERVAL)?;
            let mut state = self.lock();
            if state.stopped || state.heard_at.is_none_or(|heard| heard.elapsed() > IDLE_TIME) {
                return Ok(());
            }
            match said {
                Some(Command::Request(request)) => {
                    if let Some(output) = &mut state.output {
                        output.requested += request.length as usize;
                        output.asked_at = Instant::now();
                    }
                    state.hand_over()?;
                }
                Some(Command::PlaybackStreamKilled(_)) => {
                    return Err(io::Error::new(ErrorKind::BrokenPipe, "the output is gone").into());
                }
                _ => {}
            }
            let is_stalled = state.waiting.len() >= MAXIMUM_WAITING
                && state.output.as_ref().is_none_or(|output| output.asked_at.elapsed() > STALL_TIME);
            if is_stalled {
                return Err(io::Error::new(ErrorKind::TimedOut, "the output stopped playing").into());
            }
        }
    }

    fn stream(&self) -> protocol::PlaybackStreamParams {
        let mut properties = protocol::Props::new();
        properties.set(protocol::Prop::MediaName, c"Android Emulator");
        protocol::PlaybackStreamParams {
            sample_spec: protocol::SampleSpec {
                format: protocol::SampleFormat::S16Le,
                channels: 2,
                sample_rate: 48_000,
            },
            channel_map: protocol::ChannelMap::stereo(),
            sink_name: self.output.clone(),
            buffer_attr: protocol::stream::BufferAttr {
                target_length: SERVER_LAG as u32,
                pre_buffering: LEAD as u32,
                ..Default::default()
            },
            props: properties,
            flags: protocol::stream::StreamFlags { adjust_latency: true, ..Default::default() },
            ..Default::default()
        }
    }
}

#[cfg(test)]
mod tests {
    use std::io::{BufReader, Read};
    use std::sync::mpsc;

    use super::*;

    const WAIT: Duration = Duration::from_secs(5);

    /// Answers one client, asks for `asked` bytes and reports the sound it gets; the end of the
    /// reports is the end of the client.
    fn server(asked: u32) -> (UnixStream, mpsc::Receiver<Vec<u8>>, mpsc::Receiver<protocol::PlaybackStreamParams>) {
        let (client, socket) = UnixStream::pair().unwrap();
        let (sounds, heard) = mpsc::channel();
        let (streams, opened) = mpsc::channel();
        std::thread::spawn(move || {
            let mut writer = socket.try_clone().unwrap();
            let mut reader = BufReader::new(socket);
            let version = protocol::MAX_VERSION;
            while let Ok(header) = protocol::read_descriptor(&mut reader) {
                let mut body = vec![0; header.length as usize];
                reader.read_exact(&mut body).unwrap();
                if header.channel != u32::MAX {
                    sounds.send(body).unwrap();
                    continue;
                }
                match Command::read_tag_prefixed(&mut body.as_slice(), version).unwrap() {
                    (sequence, Command::Auth(_)) => {
                        let reply = protocol::AuthReply { version, ..Default::default() };
                        protocol::write_reply_message(&mut writer, sequence, &reply, version).unwrap();
                    }
                    (sequence, Command::SetClientName(_)) => {
                        let reply = protocol::SetClientNameReply { client_id: 1 };
                        protocol::write_reply_message(&mut writer, sequence, &reply, version).unwrap();
                    }
                    (sequence, Command::CreatePlaybackStream(stream)) => {
                        streams.send(stream).unwrap();
                        let reply = protocol::CreatePlaybackStreamReply {
                            channel: 7,
                            requested_bytes: asked,
                            ..Default::default()
                        };
                        protocol::write_reply_message(&mut writer, sequence, &reply, version).unwrap();
                        let more = Command::Request(protocol::Request { channel: 7, length: 4 });
                        protocol::write_command_message(&mut writer, u32::MAX, &more, version).unwrap();
                    }
                    (_, other) => panic!("unexpected {other:?}"),
                }
            }
        });
        (client, heard, opened)
    }

    #[test]
    fn the_server_gets_what_it_asked_for_on_the_chosen_output_until_the_player_stops() {
        let (client, heard, opened) = server(8);
        let client = Mutex::new(Some(client));
        let connect = move || client.lock().unwrap().take().ok_or_else(|| io::Error::from(ErrorKind::NotFound));
        let player = LinuxSoundPlayer::with_connection(Some("hdmi"), Box::new(connect));

        player.play(&[1; 16]);

        let stream = opened.recv_timeout(WAIT).unwrap();
        assert_eq!(stream.sink_name.as_deref(), Some(c"hdmi"));
        assert_eq!((stream.sample_spec.sample_rate, stream.sample_spec.channels), (48_000, 2));
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), [1; 8]);
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), [1; 4]);
        player.stop();
        assert_eq!(heard.recv_timeout(WAIT), Err(mpsc::RecvTimeoutError::Disconnected));
        player.play(&[1; 16]);
        assert!(!player.inner.lock().serving || player.inner.lock().waiting.is_empty());
    }
}
