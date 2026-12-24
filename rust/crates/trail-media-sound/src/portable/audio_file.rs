//! An `.m4a` file being written, and the samples that go into it.

use std::fs::File;
use std::io::BufWriter;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use syom::{AacError, EncodeOptions, Encoder};
use trail_screen_recording::AacFile;

use super::SoundError;

/// The frames of a packet the encoder makes.
const ENCODED_PACKET_FRAMES: u32 = 1_024;

/// What a file takes.
#[derive(Clone)]
pub(crate) enum AudioFormat {
    /// Interleaved Float32, which the file encodes.
    Pcm,
    /// AAC that comes encoded.
    Packets { sample_rate: u32, channels: u32, frames_per_packet: u32, audio_specific_config: Vec<u8> },
}

impl AudioFormat {
    pub fn linear_pcm(_sample_rate: u32, _channels: u32) -> Result<Self, SoundError> {
        Ok(Self::Pcm)
    }

    pub fn aac_eld(
        sample_rate: u32,
        channels: u32,
        frames_per_packet: u32,
        audio_specific_config: &[u8],
    ) -> Result<Self, SoundError> {
        if sample_rate == 0 || channels == 0 || frames_per_packet == 0 || audio_specific_config.is_empty() {
            return Err(SoundError::new("the encoded sound does not say its format"));
        }
        let audio_specific_config = audio_specific_config.to_vec();
        Ok(Self::Packets { sample_rate, channels, frames_per_packet, audio_specific_config })
    }
}

/// One buffer for the file.
pub(crate) enum AudioSample {
    /// A plane for each channel.
    Pcm(Vec<Vec<f32>>),
    Packet(Vec<u8>),
}

impl AudioSample {
    /// Interleaved Float32 frames; buffers follow each other with no gap, so none needs its place.
    pub fn pcm(
        _format: &AudioFormat,
        samples: &[f32],
        channels: usize,
        _start_frame: u64,
        _sample_rate: u32,
    ) -> Result<Self, SoundError> {
        if samples.is_empty() || channels == 0 {
            return Err(SoundError::new("empty audio payload"));
        }
        // The encoder takes nothing outside the range.
        let sample = |value: &f32| if value.is_finite() { value.clamp(-1.0, 1.0) } else { 0.0 };
        let plane = |channel| samples.iter().skip(channel).step_by(channels).map(sample).collect();
        Ok(Self::Pcm((0..channels).map(plane).collect()))
    }

    /// One compressed packet. Packets follow each other, so none needs its place.
    pub fn packet(
        _format: &AudioFormat,
        payload: &[u8],
        _start_frame: u64,
        _sample_rate: u32,
    ) -> Result<Self, SoundError> {
        if payload.is_empty() {
            return Err(SoundError::new("empty audio payload"));
        }
        Ok(Self::Packet(payload.to_vec()))
    }
}

/// Where the packets of a file come from.
enum Source {
    Encoder(Box<Encoder>),
    /// Encoded by who sends them, with this AudioSpecificConfig.
    Packets(Vec<u8>),
}

struct Writer {
    source: Source,
    file: AacFile<BufWriter<File>>,
}

impl Writer {
    fn feed(&mut self, sample: &AudioSample) -> Result<(), SoundError> {
        let file = &mut self.file;
        match (&mut self.source, sample) {
            (Source::Encoder(encoder), AudioSample::Pcm(planes)) => {
                let planes: Vec<&[f32]> = planes.iter().map(Vec::as_slice).collect();
                encoder.feed(&planes, |frame| append(file, frame.payload)).map(|_| ()).map_err(SoundError::of)
            }
            (Source::Packets(_), AudioSample::Packet(packet)) => file.append(packet).map_err(SoundError::of),
            _ => Err(SoundError::new("the sound is not of the file's kind")),
        }
    }

    fn close(self) -> Result<(), SoundError> {
        let Self { source, mut file } = self;
        match source {
            Source::Encoder(mut encoder) => {
                let info = encoder.finish(|frame| append(&mut file, frame.payload)).map_err(SoundError::of)?;
                let priming = u32::try_from(info.priming).map_err(SoundError::of)?;
                file.finish(encoder.asc(), priming, info.samples).map_err(SoundError::of)
            }
            Source::Packets(audio_specific_config) => {
                let frames = file.frames();
                file.finish(&audio_specific_config, 0, frames).map_err(SoundError::of)
            }
        }
    }
}

fn append(file: &mut AacFile<BufWriter<File>>, packet: &[u8]) -> Result<(), AacError> {
    file.append(packet).map_err(|error| AacError::encode(error.to_string()))
}

/// Shared with whoever closes it; `None` once it is closed or dropped.
pub(crate) struct AudioFile(Arc<Mutex<Option<Writer>>>);

fn lock(writer: &Mutex<Option<Writer>>) -> MutexGuard<'_, Option<Writer>> {
    writer.lock().unwrap_or_else(PoisonError::into_inner)
}

impl AudioFile {
    /// A file that encodes PCM of `format` to AAC-LC.
    pub fn aac(
        path: &Path,
        _format: &AudioFormat,
        sample_rate: u32,
        channels: u32,
        bit_rate: u32,
    ) -> Result<Self, SoundError> {
        let options = EncodeOptions::raw().with_bitrate_bps(bit_rate);
        let encoder = Encoder::new(sample_rate, channels as usize, &options).map_err(SoundError::of)?;
        Self::start(path, sample_rate, channels, ENCODED_PACKET_FRAMES, Source::Encoder(Box::new(encoder)))
    }

    /// A file that keeps the packets of `format` as they come.
    pub fn passthrough(path: &Path, format: &AudioFormat) -> Result<Self, SoundError> {
        let AudioFormat::Packets { sample_rate, channels, frames_per_packet, audio_specific_config } = format else {
            return Err(SoundError::new("PCM is not written without encoding"));
        };
        let source = Source::Packets(audio_specific_config.clone());
        Self::start(path, *sample_rate, *channels, *frames_per_packet, source)
    }

    fn start(
        path: &Path,
        sample_rate: u32,
        channels: u32,
        packet_frames: u32,
        source: Source,
    ) -> Result<Self, SoundError> {
        let file = BufWriter::new(File::create(path).map_err(SoundError::of)?);
        let file = AacFile::start(file, sample_rate, channels, packet_frames).map_err(SoundError::of)?;
        Ok(Self(Arc::new(Mutex::new(Some(Writer { source, file })))))
    }

    /// Encoding happens in `append`, far faster than sound arrives.
    pub fn is_ready(&self) -> bool {
        true
    }

    pub fn append(&mut self, sample: &AudioSample) -> Result<(), SoundError> {
        match &mut *lock(&self.0) {
            Some(writer) => writer.feed(sample),
            None => Err(SoundError::new("the file is closed")),
        }
    }

    /// Stops writing. The file's owner deletes what was written.
    pub fn cancel(&self) {
        *lock(&self.0) = None;
    }

    pub fn mark_finished(&self) {}

    pub fn closer(&self) -> AudioFileCloser {
        AudioFileCloser(self.0.clone())
    }
}

/// Finishes a file away from the lock that guards it.
pub(crate) struct AudioFileCloser(Arc<Mutex<Option<Writer>>>);

/// How a finished file closed.
pub(crate) struct CloseOutcome {
    pub completed: bool,
    pub status: i64,
    pub error: Option<SoundError>,
}

impl AudioFileCloser {
    /// Holds the calling thread until the file is closed.
    pub fn finish_writing(self) -> CloseOutcome {
        let writer = lock(&self.0).take();
        let closed = writer.map_or_else(|| Err(SoundError::new("the file is closed")), Writer::close);
        CloseOutcome { completed: closed.is_ok(), status: i64::from(closed.is_err()), error: closed.err() }
    }
}
