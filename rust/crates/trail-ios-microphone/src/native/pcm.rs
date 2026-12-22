//! Audio buffers and their conversion to headerless mono signed 16-bit PCM at 48 kHz.

use std::cell::Cell;
use std::path::Path;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, Ordering};

use block2::RcBlock;
use objc2::AllocAnyThread;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_avf_audio::{
    AVAudioBuffer, AVAudioCommonFormat, AVAudioConverter, AVAudioConverterInputStatus, AVAudioConverterOutputStatus,
    AVAudioFile, AVAudioFormat, AVAudioPCMBuffer,
};
use objc2_foundation::{NSError, NSURL};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::{error_domain, pooled};

use crate::MicrophoneAudio;

const CHUNK_FRAMES: u32 = 4_096;

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

fn invalid_format() -> TrailError {
    invalid("This audio format can\u{2019}t be converted to microphone input.")
}

/// One buffer of audio in any format.
pub struct PcmBuffer(Retained<AVAudioPCMBuffer>);

impl PcmBuffer {
    pub(crate) fn retain(buffer: &AVAudioBuffer) -> Option<Self> {
        let buffer: &AnyObject = buffer;
        buffer.downcast_ref::<AVAudioPCMBuffer>().map(|buffer| {
            // SAFETY: a retain of a live object.
            Self(unsafe { Retained::retain(std::ptr::from_ref(buffer).cast_mut()) }.expect("a reference is not null"))
        })
    }

    pub(crate) fn frames(&self) -> u32 {
        // SAFETY: a read of the buffer's length.
        unsafe { self.0.frameLength() }
    }

    /// Mono 32-bit float samples at `sample_rate`.
    pub fn float_mono(sample_rate: f64, samples: &[f32]) -> Option<Self> {
        let frames = u32::try_from(samples.len()).ok()?;
        pooled(|| {
            // SAFETY: a standard format with one channel.
            let format = unsafe {
                AVAudioFormat::initStandardFormatWithSampleRate_channels(AVAudioFormat::alloc(), sample_rate, 1)
            }?;
            // SAFETY: a buffer for that format.
            let buffer = unsafe {
                AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(AVAudioPCMBuffer::alloc(), &format, frames)
            }?;
            // SAFETY: the length is the capacity; the buffer is float, so the channel pointer is
            // not null and holds `frames` samples.
            unsafe {
                buffer.setFrameLength(frames);
                let channels = NonNull::new(buffer.floatChannelData())?;
                std::slice::from_raw_parts_mut(channels.as_ref().as_ptr(), samples.len()).copy_from_slice(samples);
            }
            Some(Self(buffer))
        })
    }
}

/// A converter belongs to a single utterance or file. It keeps the resampler's state across
/// buffers, then drains the delayed frames exactly once at the end of the input.
#[derive(Default)]
pub struct MicrophonePcmRenderer {
    converter: Option<Retained<AVAudioConverter>>,
    data: Vec<u8>,
}

// SAFETY: a converter is not tied to a thread, and `&mut self` or a lock keeps it to one at a time.
unsafe impl Send for MicrophonePcmRenderer {}

impl MicrophonePcmRenderer {
    pub fn append(&mut self, buffer: &PcmBuffer) -> TrailResult<()> {
        if buffer.frames() == 0 {
            return Ok(());
        }
        pooled(|| {
            // SAFETY: a read of the buffer's format.
            let format = unsafe { buffer.0.format() };
            if self.converter.is_none() {
                // SAFETY: 16-bit mono interleaved is a format AVFoundation supports.
                let output = unsafe {
                    AVAudioFormat::initWithCommonFormat_sampleRate_channels_interleaved(
                        AVAudioFormat::alloc(),
                        AVAudioCommonFormat::PCMFormatInt16,
                        f64::from(MicrophoneAudio::SAMPLE_RATE),
                        1,
                        true,
                    )
                }
                .ok_or_else(invalid_format)?;
                // SAFETY: two live formats; no converter when it cannot convert between them.
                let converter =
                    unsafe { AVAudioConverter::initFromFormat_toFormat(AVAudioConverter::alloc(), &format, &output) };
                if let Some(converter) = &converter {
                    // SAFETY: settings of a converter that has not converted yet.
                    unsafe {
                        converter.setDownmix(true);
                        converter.setDither(false);
                    }
                }
                self.converter = converter;
            }
            // SAFETY: a read of the converter's input format.
            let expected = self.converter.as_ref().map(|converter| unsafe { converter.inputFormat() });
            if expected.as_deref() != Some(&*format) {
                return Err(invalid_format());
            }
            self.convert(Some(buffer))
        })
    }

    pub fn finish(&mut self) -> TrailResult<Vec<u8>> {
        if self.converter.is_some() {
            pooled(|| self.convert(None))?;
        }
        if self.data.is_empty() {
            return Err(invalid("The microphone source contains no audio."));
        }
        Ok(std::mem::take(&mut self.data))
    }

    fn convert(&mut self, buffer: Option<&PcmBuffer>) -> TrailResult<()> {
        let converter = self.converter.as_ref().ok_or_else(invalid_format)?;
        // SAFETY: a buffer of the converter's own output format.
        let output = unsafe {
            AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(
                AVAudioPCMBuffer::alloc(),
                &converter.outputFormat(),
                CHUNK_FRAMES,
            )
        }
        .ok_or_else(invalid_format)?;
        let supplied = Cell::new(false);
        let input: Option<*mut AVAudioBuffer> = buffer.map(|buffer| {
            let buffer: &AVAudioBuffer = &buffer.0;
            std::ptr::from_ref(buffer).cast_mut()
        });
        let block = RcBlock::new(move |_packets: u32, status: NonNull<AVAudioConverterInputStatus>| {
            let (answer, pointer) = match input {
                None => (AVAudioConverterInputStatus::EndOfStream, std::ptr::null_mut()),
                Some(_) if supplied.get() => (AVAudioConverterInputStatus::NoDataNow, std::ptr::null_mut()),
                Some(pointer) => {
                    supplied.set(true);
                    (AVAudioConverterInputStatus::HaveData, pointer)
                }
            };
            // SAFETY: the converter passes a status for the block to fill.
            unsafe { status.as_ptr().write(answer) };
            pointer
        });
        loop {
            let mut error: Option<Retained<NSError>> = None;
            // SAFETY: the block and the buffer it returns outlive the call, which invokes it on
            // this thread.
            let status = unsafe {
                converter.convertToBuffer_error_withInputFromBlock(&output, Some(&mut error), RcBlock::as_ptr(&block))
            };
            if status == AVAudioConverterOutputStatus::Error {
                crate::LOG.debug(
                    "Could not convert microphone audio",
                    &[("domain", trail_logging::LogValue::private(error_domain(error.as_deref())))],
                );
                return Err(invalid_format());
            }
            // SAFETY: a read of the output's length.
            let frames = unsafe { output.frameLength() } as usize;
            if frames > 0 {
                // SAFETY: the output is 16-bit, so the pointer is either null or one channel
                // of `frames` samples.
                if let Some(channels) = NonNull::new(unsafe { output.int16ChannelData() }) {
                    // SAFETY: as above.
                    let samples = unsafe { std::slice::from_raw_parts(channels.as_ref().as_ptr(), frames) };
                    if self.data.len() + frames * 2 > MicrophoneAudio::MAXIMUM_BYTES {
                        return Err(invalid("Choose audio up to 5 minutes long."));
                    }
                    self.data.extend(samples.iter().flat_map(|sample| sample.to_le_bytes()));
                }
            }
            if status != AVAudioConverterOutputStatus::HaveData {
                return Ok(());
            }
            if frames == 0 {
                return Err(invalid_format());
            }
        }
    }
}

/// An audio file on the Mac, written for a test or read for a source.
pub struct PcmFile;

impl PcmFile {
    /// Writes a mono 16-bit WAV at 48 kHz.
    pub fn write_wav(path: &Path, samples: &[i16]) -> Option<()> {
        let url = NSURL::from_file_path(path)?;
        let frames = u32::try_from(samples.len()).ok()?;
        pooled(|| {
            // SAFETY: a supported format, its settings, and a buffer of `frames` 16-bit samples
            // that is filled before it is written.
            unsafe {
                let format = AVAudioFormat::initWithCommonFormat_sampleRate_channels_interleaved(
                    AVAudioFormat::alloc(),
                    AVAudioCommonFormat::PCMFormatInt16,
                    f64::from(MicrophoneAudio::SAMPLE_RATE),
                    1,
                    true,
                )?;
                let file = AVAudioFile::initForWriting_settings_commonFormat_interleaved_error(
                    AVAudioFile::alloc(),
                    &url,
                    &format.settings(),
                    AVAudioCommonFormat::PCMFormatInt16,
                    true,
                )
                .ok()?;
                let buffer =
                    AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(AVAudioPCMBuffer::alloc(), &format, frames)?;
                buffer.setFrameLength(frames);
                let channels = NonNull::new(buffer.int16ChannelData())?;
                std::slice::from_raw_parts_mut(channels.as_ref().as_ptr(), samples.len()).copy_from_slice(samples);
                file.writeFromBuffer_error(&buffer).ok()?;
                file.close();
            }
            Some(())
        })
    }
}

pub(crate) enum DecodeError {
    /// A failure with a message of its own.
    Refused(TrailError),
    /// The file could not be read; the domain says by what.
    Unreadable(String),
    Cancelled,
}

impl From<TrailError> for DecodeError {
    fn from(error: TrailError) -> Self {
        Self::Refused(error)
    }
}

/// Decodes and converts the audio file at `path`, giving up between two reads once `cancelled`.
pub(crate) fn decode_file(path: &Path, cancelled: &AtomicBool) -> Result<Vec<u8>, DecodeError> {
    let unreadable = |domain: &str| DecodeError::Unreadable(domain.to_owned());
    let url = NSURL::from_file_path(path).ok_or_else(|| unreadable("path"))?;
    pooled(|| {
        // SAFETY: opening reports its failure as an error.
        let file = unsafe { AVAudioFile::initForReading_error(AVAudioFile::alloc(), &url) }
            .map_err(|error| unreadable(&error_domain(Some(&error))))?;
        // SAFETY: a buffer of the file's processing format.
        let buffer = unsafe {
            AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(
                AVAudioPCMBuffer::alloc(),
                &file.processingFormat(),
                CHUNK_FRAMES,
            )
        }
        .map(PcmBuffer)
        .ok_or_else(|| unreadable("buffer"))?;
        let mut renderer = MicrophonePcmRenderer::default();
        // A read past the final partial buffer can fail with the end of file, so read only what
        // remains.
        loop {
            // SAFETY: reads of the open file.
            let remaining = unsafe { file.length() - file.framePosition() };
            if remaining <= 0 {
                break;
            }
            if cancelled.load(Ordering::SeqCst) {
                return Err(DecodeError::Cancelled);
            }
            let frames = u32::try_from(remaining).map_or(CHUNK_FRAMES, |remaining| remaining.min(CHUNK_FRAMES));
            // SAFETY: the buffer has the file's processing format and room for `frames`.
            unsafe { file.readIntoBuffer_frameCount_error(&buffer.0, frames) }
                .map_err(|error| unreadable(&error_domain(Some(&error))))?;
            if buffer.frames() == 0 {
                break;
            }
            renderer.append(&buffer)?;
        }
        Ok(renderer.finish()?)
    })
}
