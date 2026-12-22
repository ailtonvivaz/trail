//! The sound of one Android recording: a second scrcpy server, audio only, next to the mirror's.
//!
//! The mirror's server stays untouched (no restart of the live stream). This one runs with its own
//! `scid` (so its jar, abstract socket and guest process never collide with the mirror's),
//! `video=false`, `control=false`, `audio_codec=raw`, `audio_source=playback` and `audio_dup=true`:
//! the device keeps playing while it is captured. No fallback transport: when this cannot run, the
//! recording says so and the video carries on.
//!
//! Wire format: the tunnel's first socket gives one dummy byte (consumed by the tunnel), then 64
//! bytes of device name, the codec id (`\0raw`), then packets forever, each a 12-byte header (u64
//! big-endian `pts` in microseconds with flags in the top bits, u32 big-endian size) and PCM s16le
//! 48 kHz stereo. The stream is continuous (silence is sent too).
//!
//! Timestamps: `pts` is the device's clock, unrelated to the host's. The first packet is anchored to
//! the host clock once (its arrival minus its own duration, the time of its first sample); every
//! later packet is `anchor + (pts - first pts)`. That keeps the track continuous and immune to
//! socket jitter (a burst of packets read late is not mistaken for a gap or an overlap), and the
//! writer's silence fill takes care of real gaps. Over a recording's length the device and host
//! clocks do not drift enough to matter (measured: 35.04 s of pts in 34.99 s of samples).
//!
//! Lifecycle: `begin` starts setup immediately (jar push, server, tunnel, header) so it overlaps the
//! video's wait for its first keyframe; packets read before `attach` are dropped. A setup that
//! failed before then abandons the sink right away. `stop` ends the read, closes the sockets and
//! stops the server (process, guest process, jar), and is idempotent.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use bytes::{Bytes, BytesMut};
use trail_android::command::{AndroidCommand, CommandRunner as _, SharedCommandRunner};
use trail_android::log::STREAM;
use trail_base::{OwnedTask, SharedClock, monotonic_deadline};
use trail_logging::LogValue;

use super::android_scrcpy_dependencies::{
    AndroidScrcpyArtifactProvider, AndroidScrcpyProcessFactory, AndroidScrcpyProcessLeasing,
    AndroidScrcpyTunnelFactory,
};
use super::android_scrcpy_process::{AndroidScrcpyLaunchConfiguration, AndroidScrcpyRole};
use super::android_scrcpy_protocol::AndroidScrcpyProtocol;
use super::android_scrcpy_tunnel::{AndroidScrcpyStreamSocket, AndroidScrcpyTunnel};
use crate::shared::{ScreenAudioDeviceClockAnchor, ScreenAudioPcmBlock, ScreenAudioSampleFormat, ScreenAudioSink};

/// Why the sound could not be captured. It only reaches the debug log.
#[derive(Debug, thiserror::Error)]
pub enum AndroidScrcpyAudioError {
    #[error("startup timed out at {0}")]
    StartupTimedOut(&'static str),
    #[error("server exited at {stage}: {standard_error}")]
    ServerExited { stage: &'static str, standard_error: String },
    #[error("audio refused, codec word {0}")]
    AudioRefused(u32),
    #[error("unexpected codec word {0}")]
    UnexpectedCodec(u32),
    #[error("invalid packet size {0}")]
    InvalidPacketSize(usize),
    #[error("the audio stream ended")]
    StreamEnded,
    #[error("{0}")]
    Setup(String),
}

const STARTUP_TIMEOUT: Duration = Duration::from_secs(10);
const MAXIMUM_PACKET_BYTES: usize = 1_024 * 1_024;
const SAMPLE_RATE: u32 = 48_000;
const CHANNELS: u16 = 2;
const BYTES_PER_FRAME: usize = 4;
/// `\0raw`
const RAW_CODEC_ID: u32 = 0x0072_6177;

pub type AndroidScrcpyHostTime = Arc<dyn Fn() -> u64 + Send + Sync>;

pub struct AndroidScrcpyAudioSourceDependencies {
    pub artifact_provider: AndroidScrcpyArtifactProvider,
    pub tunnel_factory: AndroidScrcpyTunnelFactory,
    pub process_factory: AndroidScrcpyProcessFactory,
    pub clock: SharedClock,
    pub host_now: AndroidScrcpyHostTime,
}

#[derive(Default)]
struct State {
    task: Option<OwnedTask<()>>,
    sink: Option<Arc<dyn ScreenAudioSink>>,
    failed: bool,
    stopped: bool,
    socket: Option<Arc<dyn AndroidScrcpyStreamSocket>>,
    tunnel: Option<Arc<dyn AndroidScrcpyTunnel>>,
    process: Option<Arc<dyn AndroidScrcpyProcessLeasing>>,
}

struct Inner {
    adb_path: PathBuf,
    serial: String,
    session_id: u32,
    dependencies: AndroidScrcpyAudioSourceDependencies,
    state: Mutex<State>,
}

pub struct AndroidScrcpyAudioSource {
    inner: Arc<Inner>,
}

impl AndroidScrcpyAudioSource {
    /// The lowest API level with `audio_dup` (Android 13). Below it scrcpy can only take the output,
    /// which silences the device while recording (not offered).
    pub const MINIMUM_SDK_LEVEL: i64 = 33;

    /// A random `scid` in `1..=0x7FFF_FFFF`.
    pub fn random_session_id() -> u32 {
        let mut bytes = [0_u8; 4];
        if let Err(error) = getrandom::fill(&mut bytes) {
            STREAM.debug("android_audio_session_id_failed", &[("error", LogValue::private(error))]);
        }
        u32::from_le_bytes(bytes) % 0x7FFF_FFFF + 1
    }

    pub fn new(
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        session_id: u32,
        dependencies: AndroidScrcpyAudioSourceDependencies,
    ) -> Self {
        let inner = Inner {
            adb_path: adb_path.into(),
            serial: serial.into(),
            session_id,
            dependencies,
            state: Mutex::default(),
        };
        Self { inner: Arc::new(inner) }
    }

    /// The device's API level, read over adb (`ro.build.version.sdk`); `None` when it cannot be
    /// read.
    pub async fn sdk_level(adb_path: &Path, serial: &str, commands: &SharedCommandRunner) -> Option<i64> {
        let mut command =
            AndroidCommand::new(adb_path, ["-s", serial, "shell", "getprop", "ro.build.version.sdk"]);
        command.output_limit_bytes = 1_024;
        match commands.run(command, Duration::from_secs(5)).await {
            Ok(result) => {
                let level = result
                    .termination
                    .succeeded()
                    .then(|| result.standard_output.trim().parse().ok())
                    .flatten();
                if level.is_none() {
                    STREAM.debug(
                        "android_audio_sdk_level_unreadable",
                        &[
                            ("serial", LogValue::private(serial)),
                            ("termination", LogValue::private(format!("{:?}", result.termination))),
                        ],
                    );
                }
                level
            }
            Err(error) => {
                STREAM.debug(
                    "android_audio_sdk_level_failed",
                    &[("serial", LogValue::private(serial)), ("error", LogValue::private(error))],
                );
                None
            }
        }
    }

    /// Starts the setup in the background. Idempotent.
    pub fn begin(&self) {
        let mut state = self.inner.lock();
        if state.task.is_some() || state.stopped {
            return;
        }
        let inner = self.inner.clone();
        state.task = Some(OwnedTask::spawn(async move { inner.run().await }));
    }

    /// Hands over the recording's sound file. A source that already failed abandons it at once.
    pub fn attach(&self, sink: Arc<dyn ScreenAudioSink>) {
        sink.expect_pcm();
        let already_failed = {
            let mut state = self.inner.lock();
            state.sink = Some(sink.clone());
            state.failed
        };
        if already_failed {
            sink.mark_interrupted();
        }
    }

    /// Ends the capture: closes the sockets (which unblocks a read in flight), then waits for the
    /// server to be stopped and its jar removed.
    pub async fn stop(&self) {
        let (task, socket, tunnel) = {
            let mut state = self.inner.lock();
            state.stopped = true;
            (state.task.take(), state.socket.clone(), state.tunnel.clone())
        };
        close(socket, tunnel).await;
        if let Some(task) = task {
            // The closed socket and tunnel end the read and the retries; the task then cleans up.
            if task.value().await.is_none() {
                STREAM.debug("android_audio_source_task_failed", &[]);
            }
        }
    }
}

async fn close(socket: Option<Arc<dyn AndroidScrcpyStreamSocket>>, tunnel: Option<Arc<dyn AndroidScrcpyTunnel>>) {
    // Closing what is already closed proves the same.
    if let Some(socket) = socket {
        socket.close().await;
    }
    if let Some(tunnel) = tunnel {
        tunnel.close().await;
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn run(&self) {
        if let Err(error) = self.capture().await {
            if self.lock().stopped {
                STREAM.debug(
                    "android_audio_source_ended_after_stop",
                    &[("serial", LogValue::private(&self.serial)), ("error", LogValue::private(error))],
                );
            } else {
                self.fail(&error);
            }
        }
        // Shutdown of every acquired resource, whatever ended the read.
        let (socket, tunnel, process) = {
            let mut state = self.lock();
            (state.socket.take(), state.tunnel.take(), state.process.take())
        };
        close(socket, tunnel).await;
        if let Some(process) = process {
            let report = process.stop().await;
            if !report.is_clean() {
                STREAM.debug(
                    "android_audio_source_cleanup_incomplete",
                    &[("serial", LogValue::private(&self.serial)), ("issues", LogValue::public(report.issues.len()))],
                );
            }
        }
    }

    fn check_running(&self) -> Result<(), AndroidScrcpyAudioError> {
        if self.lock().stopped {
            return Err(AndroidScrcpyAudioError::Setup("stopped".to_owned()));
        }
        Ok(())
    }

    async fn capture(&self) -> Result<(), AndroidScrcpyAudioError> {
        let setup = |error: &dyn std::fmt::Display| AndroidScrcpyAudioError::Setup(error.to_string());
        let dependencies = &self.dependencies;
        let deadline = monotonic_deadline(STARTUP_TIMEOUT, dependencies.clock.now());
        let artifact = (dependencies.artifact_provider)().await.map_err(|error| setup(&error))?;
        self.check_running()?;
        let configuration = AndroidScrcpyLaunchConfiguration::new(
            self.adb_path.clone(),
            self.serial.clone(),
            artifact.file_path,
            self.session_id,
            AndroidScrcpyLaunchConfiguration::DEFAULT_MAXIMUM_SIZE,
            AndroidScrcpyLaunchConfiguration::DEFAULT_MAXIMUM_FRAMES_PER_SECOND,
            AndroidScrcpyLaunchConfiguration::DEFAULT_VIDEO_BIT_RATE,
            AndroidScrcpyRole::AudioCapture,
        )
        .map_err(|error| setup(&error))?;
        let socket_name = configuration.socket_name();
        let process = (dependencies.process_factory)(configuration).await.map_err(|error| setup(&error))?;
        // Installed before anything else can fail, so the teardown reaches it.
        self.lock().process = Some(process.clone());
        self.check_running()?;

        let tunnel = (dependencies.tunnel_factory)(self.serial.clone(), socket_name)
            .await
            .map_err(|error| setup(&error))?;
        if !self.install(|state| state.tunnel = Some(tunnel.clone())) {
            tunnel.close().await;
            return self.check_running();
        }
        let socket = self
            .bounded("socket", deadline, &process, async { tunnel.connect().await.map_err(|error| setup(&error)) })
            .await?;
        if !self.install(|state| state.socket = Some(socket.clone())) {
            socket.close().await;
            return self.check_running();
        }
        let mut reader = PacketReader { socket, buffer: BytesMut::new() };
        // Device name (64 bytes, unused) then the codec id. A zero codec id means audio is disabled
        // on the device and 1 an error while configuring it (scrcpy's own constants).
        let header = self
            .bounded("header", deadline, &process, reader.read_exactly(AndroidScrcpyProtocol::DEVICE_NAME_LENGTH + 4))
            .await?;
        let codec = big_endian(&header[header.len() - 4..]) as u32;
        if codec == 0 || codec == 1 {
            return Err(AndroidScrcpyAudioError::AudioRefused(codec));
        }
        if codec != RAW_CODEC_ID {
            return Err(AndroidScrcpyAudioError::UnexpectedCodec(codec));
        }
        self.read_packets(reader).await
    }

    /// `operation` raced against the startup deadline and the server's exit (a server that dies
    /// before the header would otherwise leave the tunnel retrying until the deadline).
    async fn bounded<T>(
        &self,
        stage: &'static str,
        deadline: u64,
        process: &Arc<dyn AndroidScrcpyProcessLeasing>,
        operation: impl Future<Output = Result<T, AndroidScrcpyAudioError>>,
    ) -> Result<T, AndroidScrcpyAudioError> {
        tokio::select! {
            biased;
            result = operation => result,
            () = self.dependencies.clock.sleep_until(deadline) => {
                Err(AndroidScrcpyAudioError::StartupTimedOut(stage))
            }
            exit = process.wait_for_exit() => Err(match exit {
                Ok(result) => AndroidScrcpyAudioError::ServerExited { stage, standard_error: result.standard_error },
                Err(error) => AndroidScrcpyAudioError::Setup(error.to_string()),
            }),
        }
    }

    async fn read_packets(&self, mut reader: PacketReader) -> Result<(), AndroidScrcpyAudioError> {
        let mut anchor = ScreenAudioDeviceClockAnchor::default();
        loop {
            let header = reader.read_exactly(12).await?;
            let flagged = big_endian(&header[..8]);
            let size = big_endian(&header[8..]) as usize;
            if size > MAXIMUM_PACKET_BYTES {
                return Err(AndroidScrcpyAudioError::InvalidPacketSize(size));
            }
            let payload = reader.read_exactly(size).await?;
            let arrived = (self.dependencies.host_now)();
            // Bit 63 marks a config packet (raw has none); bit 62 a key frame (every raw packet).
            if flagged >> 63 != 0 {
                continue;
            }
            let pts = flagged & ((1 << 62) - 1);
            let usable = payload.len() - payload.len() % BYTES_PER_FRAME;
            if usable == 0 {
                continue;
            }
            let block_nanoseconds = (usable / BYTES_PER_FRAME) as u64 * 1_000_000_000 / u64::from(SAMPLE_RATE);
            let host = anchor.host_nanoseconds(pts, arrived, block_nanoseconds);
            let sink = self.lock().sink.clone();
            if let Some(sink) = sink {
                sink.append_pcm(ScreenAudioPcmBlock {
                    samples: payload.slice(..usable),
                    format: ScreenAudioSampleFormat::Int16,
                    sample_rate: SAMPLE_RATE,
                    channels: CHANNELS,
                    host_nanoseconds: host,
                });
            }
        }
    }

    /// Mid-recording or setup failure: the video carries on. Sound already written is kept (the file
    /// ends at the last sample); with none written the sound reports `capture_failed`.
    fn fail(&self, error: &AndroidScrcpyAudioError) {
        STREAM.debug(
            "android_audio_source_failed",
            &[
                ("serial", LogValue::private(&self.serial)),
                ("error", LogValue::private(error)),
                ("fatal", LogValue::public(false)),
            ],
        );
        let sink = {
            let mut state = self.lock();
            state.failed = true;
            state.sink.clone()
        };
        if let Some(sink) = sink {
            sink.mark_interrupted();
        }
    }

    fn install(&self, install: impl FnOnce(&mut State)) -> bool {
        let mut state = self.lock();
        if state.stopped {
            return false;
        }
        install(&mut state);
        true
    }
}

fn big_endian(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0, |value, byte| (value << 8) | u64::from(*byte))
}

/// Exact-length reads over a socket that hands back whatever arrived.
struct PacketReader {
    socket: Arc<dyn AndroidScrcpyStreamSocket>,
    buffer: BytesMut,
}

impl PacketReader {
    async fn read_exactly(&mut self, count: usize) -> Result<Bytes, AndroidScrcpyAudioError> {
        while self.buffer.len() < count {
            let chunk = self
                .socket
                .read((count - self.buffer.len()).max(4_096))
                .await
                .map_err(|error| AndroidScrcpyAudioError::Setup(error.to_string()))?;
            if chunk.is_empty() {
                return Err(AndroidScrcpyAudioError::StreamEnded);
            }
            self.buffer.extend_from_slice(&chunk);
        }
        Ok(self.buffer.split_to(count).freeze())
    }
}
