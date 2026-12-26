//! The computer's inputs as headerless, mono, signed 16-bit PCM at 48 kHz.

use std::ffi::CString;
use std::io::{self, ErrorKind};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use pulseaudio::protocol::{self, Command, ProtocolError, ServerInfo, SourceInfo, SubscriptionMask};
use trail_logging::{Area, LogValue, Logger};
use trail_sound_output::{FollowedSoundDevices, SoundInputFailure, SoundInputMicrophone, SoundInputReading};
use trail_tools::{HostMicrophoneRecording, MicrophoneInput, PcmSink};

use crate::connection::{Connection, connect};
use crate::server_list::ServerList;

static LOG: Logger = Logger::new(Area::Media, "microphone");

/// The server sends this much at a time: 0.02 s.
const FRAGMENT: u32 = 48_000 * 2 / 50;

/// The microphones the user's sound server offers.
pub fn host_microphone() -> SoundInputMicrophone {
    let inputs = FollowedSoundDevices::start(|| {
        ServerList::open(SubscriptionMask::SOURCE, |server| {
            let sources: Vec<SourceInfo> = server.request(&Command::GetSourceInfoList)?;
            Ok(reading(&sources, &server.request(&Command::GetServerInfo)?))
        })
    });
    let open = |input: &str, on_failure, on_pcm| record(connect()?, input, on_failure, on_pcm);
    SoundInputMicrophone::new(inputs, Box::new(open))
}

fn reading(sources: &[SourceInfo], server: &ServerInfo) -> SoundInputReading {
    let inputs = sources
        .iter()
        // What an output plays is not something a microphone hears.
        .filter(|source| source.monitor_of_sink_index.is_none() && source.monitor_of_sink_name.is_none())
        .map(|source| {
            let id = source.name.to_string_lossy().into_owned();
            let name = source.description.as_ref().map(|name| name.to_string_lossy().into_owned());
            MicrophoneInput { name: name.unwrap_or_else(|| id.clone()), id }
        })
        .collect();
    let default_input = server.default_source_name.as_ref().map(|name| name.to_string_lossy().into_owned());
    SoundInputReading::new(inputs, default_input)
}

struct Recording {
    socket: UnixStream,
    stopped: Arc<AtomicBool>,
}

impl HostMicrophoneRecording for Recording {
    fn stop(&self) {
        if self.stopped.swap(true, Ordering::SeqCst) {
            return;
        }
        if let Err(error) = self.socket.shutdown(Shutdown::Both) {
            LOG.debug("The sound server had already closed the input", &[("error", LogValue::error(&error))]);
        }
    }
}

impl Drop for Recording {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Records on a thread of its own, which the recording's end closes. The caller has the recording
/// before the server is asked, so a slow server does not hold it.
fn record(
    socket: UnixStream,
    input: &str,
    on_failure: SoundInputFailure,
    on_pcm: PcmSink,
) -> io::Result<Box<dyn HostMicrophoneRecording>> {
    let input = CString::new(input).map_err(|error| io::Error::new(ErrorKind::InvalidInput, error))?;
    let stopped = Arc::new(AtomicBool::new(false));
    let recording = Recording { socket: socket.try_clone()?, stopped: stopped.clone() };
    std::thread::Builder::new().name("trail-microphone".to_owned()).spawn(move || {
        let Err(error) = listen(socket, input, &stopped, &on_pcm) else { return };
        if !stopped.swap(true, Ordering::SeqCst) {
            LOG.debug("The microphone stopped on its own", &[("error", LogValue::error(&error))]);
            on_failure();
        }
    })?;
    Ok(Box::new(recording))
}

/// Ends when the socket closes or the server ends the recording.
fn listen(socket: UnixStream, input: CString, stopped: &AtomicBool, on_pcm: &PcmSink) -> Result<(), ProtocolError> {
    let mut connection = Connection::open(socket)?;
    let mut properties = protocol::Props::new();
    properties.set(protocol::Prop::MediaName, c"Device microphone");
    let stream: protocol::CreateRecordStreamReply =
        connection.request(&Command::CreateRecordStream(protocol::RecordStreamParams {
            sample_spec: protocol::SampleSpec {
                format: protocol::SampleFormat::S16Le,
                channels: 1,
                sample_rate: 48_000,
            },
            channel_map: protocol::ChannelMap::mono(),
            source_name: Some(input),
            buffer_attr: protocol::stream::BufferAttr { fragment_size: FRAGMENT, ..Default::default() },
            // A device's microphone is the input a person chose: it does not move to another one.
            flags: protocol::stream::StreamFlags { adjust_latency: true, no_move: true, ..Default::default() },
            props: properties,
            ..Default::default()
        }))?;
    while !stopped.load(Ordering::SeqCst) {
        match connection.next_or_sound()? {
            Ok(Command::RecordStreamKilled(_)) => {
                return Err(io::Error::new(ErrorKind::BrokenPipe, "the input is gone").into());
            }
            Err((channel, pcm)) if channel == stream.channel => on_pcm(&pcm),
            _ => {}
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::io::{BufReader, Read};
    use std::sync::mpsc;
    use std::time::Duration;

    use super::*;

    const WAIT: Duration = Duration::from_secs(5);

    #[test]
    fn an_input_has_its_description_and_what_an_output_plays_is_not_one() {
        let source = |name: &std::ffi::CStr, description: Option<&std::ffi::CStr>, monitor| SourceInfo {
            name: name.into(),
            description: description.map(Into::into),
            monitor_of_sink_index: monitor,
            ..Default::default()
        };
        let sources = [source(c"mic", Some(c"Microphone"), None), source(c"speakers.monitor", None, Some(1))];
        let server =
            |default: &std::ffi::CStr| ServerInfo { default_source_name: Some(default.into()), ..Default::default() };
        let inputs = vec![MicrophoneInput { id: "mic".into(), name: "Microphone".into() }];
        assert_eq!(
            reading(&sources, &server(c"mic")),
            SoundInputReading { inputs: inputs.clone(), default_input: Some("mic".into()) }
        );
        assert_eq!(reading(&sources, &server(c"speakers.monitor")), SoundInputReading { inputs, default_input: None });
    }

    /// Answers one client that records, sends it `sound` and leaves when told.
    fn server(sound: &'static [u8]) -> (UnixStream, mpsc::Receiver<Option<CString>>, mpsc::Sender<()>) {
        let (client, socket) = UnixStream::pair().unwrap();
        let (inputs, asked) = mpsc::channel();
        let (leave, left) = mpsc::channel();
        std::thread::spawn(move || {
            let mut writer = socket.try_clone().unwrap();
            let mut reader = BufReader::new(socket);
            let version = protocol::MAX_VERSION;
            loop {
                let Ok(header) = protocol::read_descriptor(&mut reader) else { return };
                let mut body = vec![0; header.length as usize];
                reader.read_exact(&mut body).unwrap();
                match Command::read_tag_prefixed(&mut body.as_slice(), version).unwrap() {
                    (sequence, Command::Auth(_)) => {
                        let reply = protocol::AuthReply { version, ..Default::default() };
                        protocol::write_reply_message(&mut writer, sequence, &reply, version).unwrap();
                    }
                    (sequence, Command::SetClientName(_)) => {
                        let reply = protocol::SetClientNameReply { client_id: 1 };
                        protocol::write_reply_message(&mut writer, sequence, &reply, version).unwrap();
                    }
                    (sequence, Command::CreateRecordStream(stream)) => {
                        inputs.send(stream.source_name).unwrap();
                        let reply = protocol::CreateRecordStreamReply { channel: 3, ..Default::default() };
                        protocol::write_reply_message(&mut writer, sequence, &reply, version).unwrap();
                        protocol::write_memblock(&mut writer, 3, sound, 0).unwrap();
                        // An error is the test that ended.
                        let _ = left.recv();
                        return;
                    }
                    (_, other) => panic!("unexpected {other:?}"),
                }
            }
        });
        (client, asked, leave)
    }

    #[test]
    fn the_chosen_input_is_heard_and_only_an_end_nobody_asked_for_is_a_failure() {
        for asked_to_stop in [true, false] {
            let (client, asked, leave) = server(&[1, 2, 3, 4]);
            let (sounds, heard) = mpsc::channel();
            let (failures, failed) = mpsc::channel();
            let recording = record(
                client,
                "mic",
                Arc::new(move || failures.send(()).unwrap()),
                Arc::new(move |pcm| sounds.send(pcm.to_vec()).unwrap()),
            )
            .unwrap();
            assert_eq!(asked.recv_timeout(WAIT).unwrap().as_deref(), Some(c"mic"));
            assert_eq!(heard.recv_timeout(WAIT).unwrap(), [1, 2, 3, 4]);
            if asked_to_stop {
                recording.stop();
                assert_eq!(failed.recv_timeout(WAIT), Err(mpsc::RecvTimeoutError::Disconnected));
            } else {
                leave.send(()).unwrap();
                assert_eq!(failed.recv_timeout(WAIT), Ok(()));
            }
        }
    }
}
