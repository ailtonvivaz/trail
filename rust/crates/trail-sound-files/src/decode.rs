//! One sound file as one channel of samples in -1...1 at the file's own rate.

use std::fs::File;
use std::io::{BufReader, Cursor, Read, Seek, SeekFrom};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

use syom::{AacError, DecodeOptions};

/// The longest sound a microphone plays, in seconds.
pub(crate) const MAXIMUM_SECONDS: usize = 5 * 60;

pub(crate) struct Sound {
    pub samples: Vec<f32>,
    pub rate: u32,
}

#[derive(Debug)]
pub(crate) enum DecodeError {
    TooLong,
    Cancelled,
    /// Not a sound this crate reads, or damaged; the text says what failed.
    Unreadable(String),
}

fn unreadable(error: impl std::fmt::Display) -> DecodeError {
    DecodeError::Unreadable(error.to_string())
}

/// The channels of a sound mixed into one as they arrive.
struct Mix<'a> {
    sound: Sound,
    channels: usize,
    sum: f32,
    heard: usize,
    cancelled: &'a AtomicBool,
}

impl<'a> Mix<'a> {
    fn new(rate: u32, channels: usize, cancelled: &'a AtomicBool) -> Result<Self, DecodeError> {
        if rate == 0 || channels == 0 {
            return Err(unreadable("the sound has no rate or no channel"));
        }
        Ok(Self { sound: Sound { samples: Vec::new(), rate }, channels, sum: 0.0, heard: 0, cancelled })
    }

    /// The next sample of the interleaved channels.
    fn push(&mut self, sample: f32) -> Result<(), DecodeError> {
        self.sum += sample;
        self.heard += 1;
        if self.heard < self.channels {
            return Ok(());
        }
        self.sound.samples.push(self.sum / self.channels as f32);
        (self.sum, self.heard) = (0.0, 0);
        let length = self.sound.samples.len();
        if length > MAXIMUM_SECONDS * self.sound.rate as usize {
            return Err(DecodeError::TooLong);
        }
        if length.is_multiple_of(16_384) && self.cancelled.load(Ordering::SeqCst) {
            return Err(DecodeError::Cancelled);
        }
        Ok(())
    }

    fn extend(&mut self, samples: impl IntoIterator<Item = f32>) -> Result<(), DecodeError> {
        samples.into_iter().try_for_each(|sample| self.push(sample))
    }
}

pub(crate) fn decode(path: &Path, cancelled: &AtomicBool) -> Result<Sound, DecodeError> {
    let mut file = BufReader::new(File::open(path).map_err(unreadable)?);
    let mut start = Vec::with_capacity(12);
    file.by_ref().take(12).read_to_end(&mut start).map_err(unreadable)?;
    file.seek(SeekFrom::Start(0)).map_err(unreadable)?;
    if start.starts_with(b"RIFF") && start.ends_with(b"WAVE") {
        wav(file, cancelled)
    } else if start.starts_with(b"fLaC") {
        flac(file, cancelled)
    } else if start.starts_with(b"OggS") {
        vorbis(file, cancelled)
    } else if start.get(4..8) == Some(b"ftyp") || is_adts(&start) {
        aac(path, cancelled)
    } else {
        mp3(file, cancelled)
    }
}

/// AAC with its own headers, which differs from MP3 in the two layer bits being zero.
fn is_adts(start: &[u8]) -> bool {
    matches!(start, [0xFF, second, ..] if second & 0xF6 == 0xF0)
}

/// A WAV file already in memory.
pub(crate) fn decode_wav(bytes: &[u8]) -> Result<Sound, DecodeError> {
    wav(Cursor::new(bytes), &AtomicBool::new(false))
}

fn wav(file: impl Read, cancelled: &AtomicBool) -> Result<Sound, DecodeError> {
    let mut reader = hound::WavReader::new(file).map_err(unreadable)?;
    let spec = reader.spec();
    let mut mix = Mix::new(spec.sample_rate, usize::from(spec.channels), cancelled)?;
    match spec.sample_format {
        hound::SampleFormat::Float => {
            for sample in reader.samples::<f32>() {
                mix.push(sample.map_err(unreadable)?)?;
            }
        }
        hound::SampleFormat::Int => {
            let full = (1_u64 << (spec.bits_per_sample - 1)) as f32;
            for sample in reader.samples::<i32>() {
                mix.push(sample.map_err(unreadable)? as f32 / full)?;
            }
        }
    }
    Ok(mix.sound)
}

fn flac(file: BufReader<File>, cancelled: &AtomicBool) -> Result<Sound, DecodeError> {
    let mut reader = claxon::FlacReader::new(file).map_err(unreadable)?;
    let info = reader.streaminfo();
    let mut mix = Mix::new(info.sample_rate, info.channels as usize, cancelled)?;
    let full = (1_u64 << (info.bits_per_sample - 1)) as f32;
    for sample in reader.samples() {
        mix.push(sample.map_err(unreadable)? as f32 / full)?;
    }
    Ok(mix.sound)
}

fn vorbis(file: BufReader<File>, cancelled: &AtomicBool) -> Result<Sound, DecodeError> {
    let mut reader = lewton::inside_ogg::OggStreamReader::new(file).map_err(unreadable)?;
    let head = &reader.ident_hdr;
    let mut mix = Mix::new(head.audio_sample_rate, usize::from(head.audio_channels), cancelled)?;
    while let Some(packet) = reader.read_dec_packet_itl().map_err(unreadable)? {
        mix.extend(packet.into_iter().map(|sample| f32::from(sample) / 32_768.0))?;
    }
    Ok(mix.sound)
}

fn mp3(file: BufReader<File>, cancelled: &AtomicBool) -> Result<Sound, DecodeError> {
    let mut reader = nanomp3::Reader::<_, f32>::new(file).map_err(unreadable)?;
    let Some(channels) = reader.channels() else { return Err(unreadable("no known sound format")) };
    let mut mix = Mix::new(reader.sample_rate(), usize::from(channels.num()), cancelled)?;
    while let Some(frame) = reader.read_frame().map_err(unreadable)? {
        mix.extend(frame.iter().copied())?;
    }
    Ok(mix.sound)
}

fn aac(path: &Path, cancelled: &AtomicBool) -> Result<Sound, DecodeError> {
    let mut options = DecodeOptions::speech();
    options.max_duration_secs = MAXIMUM_SECONDS as f64;
    let decoded = syom::read_with(path, &options).map_err(|error| match error {
        AacError::TooLong { .. } => DecodeError::TooLong,
        other => unreadable(other),
    })?;
    if cancelled.load(Ordering::SeqCst) {
        return Err(DecodeError::Cancelled);
    }
    let samples = decoded.channels.into_iter().next().unwrap_or_default();
    Ok(Sound { samples, rate: decoded.sample_rate })
}
