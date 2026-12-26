//! One of the sound server's outputs, for the shared player.

use std::ffi::CString;
use std::io::{self, ErrorKind, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::time::Duration;

use pulseaudio::protocol::{self, Command, ProtocolError};
use trail_logging::{Area, LogValue, Logger};
use trail_sound_output::{
    LEAD, OUTPUT_LAG, OpenSoundOutput, SAMPLE_RATE, SoundOutputRequests, SoundOutputWriter, SoundPlayer,
};

use crate::connection::{Connection, connect};

static LOG: Logger = Logger::new(Area::Media, "sound-output");

/// `output` is the ID of one of [`crate::host_sound_outputs`]; `None` follows the computer's current
/// output.
pub fn sound_player(output: Option<&str>) -> SoundPlayer {
    player_with(output, connect)
}

fn player_with(
    output: Option<&str>,
    connect: impl Fn() -> io::Result<UnixStream> + Send + Sync + 'static,
) -> SoundPlayer {
    // An ID comes from the server's own names, which have no NUL.
    let output = output.and_then(|output| CString::new(output).ok());
    SoundPlayer::new(move || open(connect()?, output.clone()).map_err(io::Error::other))
}

fn open(socket: UnixStream, output: Option<CString>) -> Result<OpenSoundOutput, ProtocolError> {
    let mut connection = Connection::open(socket)?;
    let stream: protocol::CreatePlaybackStreamReply =
        connection.request(&Command::CreatePlaybackStream(stream(output)))?;
    Ok(OpenSoundOutput {
        writer: Box::new(Writer { socket: connection.socket()?, channel: stream.channel }),
        requests: Box::new(Requests(connection)),
        requested: stream.requested_bytes as usize,
    })
}

struct Writer {
    socket: UnixStream,
    channel: u32,
}

impl SoundOutputWriter for Writer {
    fn write(&mut self, pcm: &[u8]) -> io::Result<()> {
        let mut message = Vec::with_capacity(protocol::DESCRIPTOR_SIZE + pcm.len());
        protocol::write_memblock(&mut message, self.channel, pcm, 0).map_err(io::Error::other)?;
        self.socket.write_all(&message)
    }

    /// The server drops what it still had when its client leaves.
    fn close(&mut self) {
        if let Err(error) = self.socket.shutdown(Shutdown::Both) {
            LOG.debug("The sound server had already closed the output", &[("error", LogValue::error(&error))]);
        }
    }
}

struct Requests(Connection);

impl SoundOutputRequests for Requests {
    fn next(&mut self, wait: Duration) -> io::Result<Option<usize>> {
        match self.0.next(wait).map_err(io::Error::other)? {
            Some(Command::Request(request)) => Ok(Some(request.length as usize)),
            Some(Command::PlaybackStreamKilled(_)) => Err(io::Error::new(ErrorKind::BrokenPipe, "the output is gone")),
            _ => Ok(None),
        }
    }
}

fn stream(output: Option<CString>) -> protocol::PlaybackStreamParams {
    let mut properties = protocol::Props::new();
    properties.set(protocol::Prop::MediaName, c"Android Emulator");
    protocol::PlaybackStreamParams {
        sample_spec: protocol::SampleSpec {
            format: protocol::SampleFormat::S16Le,
            channels: trail_sound_output::CHANNELS,
            sample_rate: SAMPLE_RATE,
        },
        channel_map: protocol::ChannelMap::stereo(),
        sink_name: output,
        buffer_attr: protocol::stream::BufferAttr {
            target_length: OUTPUT_LAG as u32,
            pre_buffering: LEAD as u32,
            ..Default::default()
        },
        props: properties,
        flags: protocol::stream::StreamFlags { adjust_latency: true, ..Default::default() },
        ..Default::default()
    }
}

#[cfg(test)]
mod tests {
    use std::io::{BufReader, Read};
    use std::sync::{Mutex, mpsc};

    use trail_android_tools::SoundPlaying;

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
        let player = player_with(Some("hdmi"), connect);

        player.play(&[1; 16]);

        let stream = opened.recv_timeout(WAIT).unwrap();
        assert_eq!(stream.sink_name.as_deref(), Some(c"hdmi"));
        assert_eq!((stream.sample_spec.sample_rate, stream.sample_spec.channels), (48_000, 2));
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), [1; 8]);
        assert_eq!(heard.recv_timeout(WAIT).unwrap(), [1; 4]);
        player.stop();
        assert_eq!(heard.recv_timeout(WAIT), Err(mpsc::RecvTimeoutError::Disconnected));
    }
}
