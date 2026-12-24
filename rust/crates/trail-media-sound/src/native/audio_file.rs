//! An `.m4a` file being written, and the sample buffers that go into it.

use std::ffi::c_void;
use std::path::Path;
use std::ptr::{self, NonNull};
use std::sync::mpsc;

use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_av_foundation::{
    AVAssetWriter, AVAssetWriterInput, AVAssetWriterStatus, AVFileTypeAppleM4A, AVMediaTypeAudio,
};
use objc2_avf_audio::{AVEncoderBitRateKey, AVFormatIDKey, AVNumberOfChannelsKey, AVSampleRateKey};
use objc2_core_audio_types::{
    AudioStreamBasicDescription, AudioStreamPacketDescription, kAudioFormatFlagIsFloat, kAudioFormatFlagIsPacked,
    kAudioFormatLinearPCM, kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_ELD,
};
use objc2_core_foundation::CFRetained;
use objc2_core_media::{
    CMAudioFormatDescription, CMAudioFormatDescriptionCreate, CMAudioSampleBufferCreateReadyWithPacketDescriptions,
    CMBlockBuffer, CMSampleBuffer, CMTime, kCMBlockBufferAssureMemoryNowFlag,
};
use objc2_foundation::{NSDictionary, NSNumber, NSString};
use trail_ios_toolchain::native::pooled;

use super::support::{SoundError, compressed_description, file_url};
use crate::screen_audio_block::ScreenAudioMagicCookie;

#[derive(Clone)]
pub(crate) struct AudioFormat(CFRetained<CMAudioFormatDescription>);

// SAFETY: a format description is immutable once created.
unsafe impl Send for AudioFormat {}

impl AudioFormat {
    /// Interleaved Float32.
    pub fn linear_pcm(sample_rate: u32, channels: u32) -> Result<Self, SoundError> {
        let frame_bytes = size_of::<f32>() as u32 * channels;
        let description = AudioStreamBasicDescription {
            mSampleRate: f64::from(sample_rate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: frame_bytes,
            mFramesPerPacket: 1,
            mBytesPerFrame: frame_bytes,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0,
        };
        Self::create(description, &[], "PCM")
    }

    pub fn aac_eld(
        sample_rate: u32,
        channels: u32,
        frames_per_packet: u32,
        audio_specific_config: &[u8],
    ) -> Result<Self, SoundError> {
        let description = compressed_description(kAudioFormatMPEG4AAC_ELD, sample_rate, channels, frames_per_packet);
        Self::create(description, &ScreenAudioMagicCookie::esds(audio_specific_config), "AAC-ELD")
    }

    fn create(
        mut description: AudioStreamBasicDescription,
        magic_cookie: &[u8],
        kind: &str,
    ) -> Result<Self, SoundError> {
        let cookie: *const c_void = if magic_cookie.is_empty() { ptr::null() } else { magic_cookie.as_ptr().cast() };
        let mut format: *const CMAudioFormatDescription = ptr::null();
        // SAFETY: the description and the out pointer are live locals, there is no channel layout,
        // and the cookie is null or a live slice of the length given.
        let status = unsafe {
            CMAudioFormatDescriptionCreate(
                None,
                NonNull::from(&mut description),
                0,
                ptr::null(),
                magic_cookie.len(),
                cookie,
                None,
                NonNull::from(&mut format),
            )
        };
        match NonNull::new(format.cast_mut()) {
            // SAFETY: a successful creation hands over one reference.
            Some(format) if status == 0 => Ok(Self(unsafe { CFRetained::from_raw(format) })),
            _ => Err(SoundError::new(format!("CMAudioFormatDescriptionCreate ({kind}) failed: {status}"))),
        }
    }
}

/// One buffer for the file's input.
pub(crate) struct AudioSample(CFRetained<CMSampleBuffer>);

// SAFETY: a ready sample buffer is not changed after it is made; whoever holds it may hand it on
// from any thread.
unsafe impl Send for AudioSample {}

impl AudioSample {
    /// Interleaved Float32 frames whose first sits at `start_frame` of the track.
    pub fn pcm(
        format: &AudioFormat,
        samples: &[f32],
        channels: usize,
        start_frame: u64,
        sample_rate: u32,
    ) -> Result<Self, SoundError> {
        let bytes: Vec<u8> = samples.iter().flat_map(|sample| sample.to_ne_bytes()).collect();
        Self::create(format, &bytes, samples.len() / channels.max(1), start_frame, sample_rate, None)
    }

    /// One compressed packet.
    pub fn packet(
        format: &AudioFormat,
        payload: &[u8],
        start_frame: u64,
        sample_rate: u32,
    ) -> Result<Self, SoundError> {
        let description = AudioStreamPacketDescription {
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: payload.len() as u32,
        };
        Self::create(format, payload, 1, start_frame, sample_rate, Some(&description))
    }

    fn create(
        format: &AudioFormat,
        bytes: &[u8],
        sample_count: usize,
        start_frame: u64,
        sample_rate: u32,
        packet: Option<&AudioStreamPacketDescription>,
    ) -> Result<Self, SoundError> {
        if bytes.is_empty() {
            return Err(SoundError::new("empty audio payload"));
        }
        pooled(|| {
            let mut block: *mut CMBlockBuffer = ptr::null_mut();
            // SAFETY: the block buffer allocates its own memory of the given length; the out
            // pointer is a live local.
            let status = unsafe {
                CMBlockBuffer::create_with_memory_block(
                    None,
                    ptr::null_mut(),
                    bytes.len(),
                    None,
                    ptr::null(),
                    0,
                    bytes.len(),
                    kCMBlockBufferAssureMemoryNowFlag,
                    NonNull::from(&mut block),
                )
            };
            let block = match NonNull::new(block) {
                // SAFETY: a successful creation hands over one reference.
                Some(block) if status == 0 => unsafe { CFRetained::from_raw(block) },
                _ => return Err(SoundError::new(format!("CMBlockBufferCreateWithMemoryBlock failed: {status}"))),
            };
            // SAFETY: the source is a live slice and the block holds exactly its length.
            let status = unsafe {
                CMBlockBuffer::replace_data_bytes(NonNull::from(bytes).cast::<c_void>(), &block, 0, bytes.len())
            };
            if status != 0 {
                return Err(SoundError::new(format!("CMBlockBufferReplaceDataBytes failed: {status}")));
            }
            let mut sample: *mut CMSampleBuffer = ptr::null_mut();
            // SAFETY: the block and the format are live, the packet description is null or a live
            // one for the single packet, and the out pointer is a live local.
            let status = unsafe {
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    None,
                    &block,
                    &format.0,
                    sample_count as isize,
                    CMTime::new(start_frame as i64, sample_rate as i32),
                    packet.map_or(ptr::null(), ptr::from_ref),
                    NonNull::from(&mut sample),
                )
            };
            match NonNull::new(sample) {
                // SAFETY: a successful creation hands over one reference.
                Some(sample) if status == 0 => Ok(Self(unsafe { CFRetained::from_raw(sample) })),
                _ => Err(SoundError::new(format!(
                    "CMAudioSampleBufferCreateReadyWithPacketDescriptions failed: {status}"
                ))),
            }
        })
    }
}

pub(crate) struct AudioFile {
    writer: Retained<AVAssetWriter>,
    input: Retained<AVAssetWriterInput>,
}

// SAFETY: AVFoundation's writer may be driven from any thread one call at a time; its owner keeps it
// behind a mutex.
unsafe impl Send for AudioFile {}

impl AudioFile {
    /// A file that encodes PCM of `format` to AAC-LC.
    pub fn aac(
        path: &Path,
        format: &AudioFormat,
        sample_rate: u32,
        channels: u32,
        bit_rate: u32,
    ) -> Result<Self, SoundError> {
        pooled(|| {
            // SAFETY: constant strings the framework exports for the life of the process.
            let keys = unsafe { (AVFormatIDKey, AVSampleRateKey, AVNumberOfChannelsKey, AVEncoderBitRateKey) };
            let (Some(format_id), Some(rate), Some(count), Some(bits)) = keys else {
                return Err(SoundError::new("the writer refused the audio input"));
            };
            let values = [
                NSNumber::new_u32(kAudioFormatMPEG4AAC),
                NSNumber::new_u32(sample_rate),
                NSNumber::new_u32(channels),
                NSNumber::new_u32(bit_rate),
            ];
            let values: [&AnyObject; 4] = [&values[0], &values[1], &values[2], &values[3]];
            let settings = NSDictionary::<NSString, AnyObject>::from_slices(&[format_id, rate, count, bits], &values);
            Self::start(path, Some(&settings), format)
        })
    }

    /// A file that takes packets of `format` as they are.
    pub fn passthrough(path: &Path, format: &AudioFormat) -> Result<Self, SoundError> {
        pooled(|| Self::start(path, None, format))
    }

    fn start(
        path: &Path,
        settings: Option<&NSDictionary<NSString, AnyObject>>,
        format: &AudioFormat,
    ) -> Result<Self, SoundError> {
        // SAFETY: constant strings the framework exports for the life of the process.
        let (file_type, media_type) = unsafe { (AVFileTypeAppleM4A, AVMediaTypeAudio) };
        let (Some(file_type), Some(media_type)) = (file_type, media_type) else {
            return Err(SoundError::new("the writer did not start"));
        };
        // SAFETY: a file URL and a file type of the framework's.
        let writer = unsafe { AVAssetWriter::assetWriterWithURL_fileType_error(&file_url(path), file_type) }
            .map_err(|error| SoundError::of(&error))?;
        // SAFETY: the settings hold the keys and numbers the audio input documents (or none, to pass
        // packets through), and the hint describes the buffers that will be appended.
        let input = unsafe {
            AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings_sourceFormatHint(
                media_type,
                settings,
                Some(&format.0),
            )
        };
        // SAFETY: plain calls on a writer and an input this function owns, in the documented order.
        unsafe {
            input.setExpectsMediaDataInRealTime(true);
            if !writer.canAddInput(&input) {
                return Err(SoundError::new("the writer refused the audio input"));
            }
            writer.addInput(&input);
            if !writer.startWriting() {
                return Err(writer
                    .error()
                    .map_or_else(|| SoundError::new("the writer did not start"), |error| SoundError::of(&error)));
            }
            writer.startSessionAtSourceTime(CMTime::new(0, 1));
        }
        Ok(Self { writer, input })
    }

    pub fn is_ready(&self) -> bool {
        // SAFETY: a property read on a live input.
        unsafe { self.input.isReadyForMoreMediaData() }
    }

    pub fn append(&mut self, sample: &AudioSample) -> Result<(), SoundError> {
        pooled(|| {
            // SAFETY: the input is writing and the buffer has the format hinted to it.
            if unsafe { self.input.appendSampleBuffer(&sample.0) } {
                return Ok(());
            }
            // SAFETY: a property read on a live writer.
            Err(unsafe { self.writer.error() }
                .map_or_else(|| SoundError::new("the audio append was refused"), |error| SoundError::of(&error)))
        })
    }

    /// Stops writing and lets the framework drop the file.
    pub fn cancel(&self) {
        // SAFETY: called only before the file is handed over to be finished.
        pooled(|| unsafe { self.writer.cancelWriting() });
    }

    pub fn mark_finished(&self) {
        // SAFETY: called once, on an input that is writing.
        pooled(|| unsafe { self.input.markAsFinished() });
    }

    pub fn closer(&self) -> AudioFileCloser {
        AudioFileCloser(self.writer.clone())
    }
}

/// Finishes a file away from the lock that guards it.
pub(crate) struct AudioFileCloser(Retained<AVAssetWriter>);

// SAFETY: finishing is the only call left on the writer, and the framework takes it from any thread.
unsafe impl Send for AudioFileCloser {}

/// How a finished file closed.
pub(crate) struct CloseOutcome {
    pub completed: bool,
    pub status: i64,
    pub error: Option<SoundError>,
}

impl AudioFileCloser {
    /// Holds the calling thread until the file is closed.
    pub fn finish_writing(self) -> CloseOutcome {
        pooled(|| {
            let (sender, receiver) = mpsc::channel();
            let handler = RcBlock::new(move || {
                // The receiver waits below until this arrives.
                let _ = sender.send(());
            });
            // SAFETY: the input was marked finished, and the handler has the declared signature.
            unsafe { self.0.finishWritingWithCompletionHandler(&handler) };
            drop(handler);
            // A dropped sender ends the wait too: the status below then tells what happened.
            let _ = receiver.recv();
            // SAFETY: property reads on a live writer.
            let (status, error) = unsafe { (self.0.status(), self.0.error()) };
            CloseOutcome {
                completed: status == AVAssetWriterStatus::Completed,
                status: status.0 as i64,
                error: error.map(|error| SoundError::of(&error)),
            }
        })
    }
}
