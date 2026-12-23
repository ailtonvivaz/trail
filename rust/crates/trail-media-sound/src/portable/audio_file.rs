//! An `.m4a` file being written, and the samples that go into it.

use std::fs::File;
use std::io::BufWriter;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use syom::{AacError, EncodeOptions, Encoder};
use trail_screen_recording::AacFile;

use super::SoundError;

/// Interleaved Float32: the only format written here.
#[derive(Clone)]
pub(crate) struct AudioFormat;

impl AudioFormat {
    pub fn linear_pcm(_sample_rate: u32, _channels: u32) -> Result<Self, SoundError> {
        Ok(Self)
    }

    pub fn aac_eld(
        _sample_rate: u32,
        _channels: u32,
        _frames_per_packet: u32,
        _magic_cookie: &[u8],
    ) -> Result<Self, SoundError> {
        Err(encoded_source())
    }
}

fn encoded_source() -> SoundError {
    SoundError::new("sound that arrives encoded is not written on this system")
}

/// One buffer for the file: a plane for each channel.
pub(crate) struct AudioSample(Vec<Vec<f32>>);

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
        Ok(Self((0..channels).map(plane).collect()))
    }

    pub fn packet(
        _format: &AudioFormat,
        _payload: &[u8],
        _start_frame: u64,
        _sample_rate: u32,
    ) -> Result<Self, SoundError> {
        Err(encoded_source())
    }
}

struct Writer {
    encoder: Encoder,
    file: AacFile<BufWriter<File>>,
}

impl Writer {
    fn feed(&mut self, sample: &AudioSample) -> Result<(), SoundError> {
        let planes: Vec<&[f32]> = sample.0.iter().map(Vec::as_slice).collect();
        let file = &mut self.file;
        self.encoder.feed(&planes, |frame| append(file, frame.payload)).map_err(SoundError::of)?;
        Ok(())
    }

    fn close(mut self) -> Result<(), SoundError> {
        let file = &mut self.file;
        let info = self.encoder.finish(|frame| append(file, frame.payload)).map_err(SoundError::of)?;
        let priming = u32::try_from(info.priming).map_err(SoundError::of)?;
        self.file.finish(self.encoder.asc(), priming, info.samples).map_err(SoundError::of)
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
        let file = BufWriter::new(File::create(path).map_err(SoundError::of)?);
        let file = AacFile::start(file, sample_rate, channels).map_err(SoundError::of)?;
        Ok(Self(Arc::new(Mutex::new(Some(Writer { encoder, file })))))
    }

    pub fn passthrough(_path: &Path, _format: &AudioFormat) -> Result<Self, SoundError> {
        Err(encoded_source())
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
