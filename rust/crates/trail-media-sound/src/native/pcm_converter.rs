//! A streaming conversion of interleaved PCM to interleaved Float32 at the file's rate.

use std::cell::Cell;
use std::ptr::{self, NonNull};

use block2::RcBlock;
use objc2::AnyThread;
use objc2::rc::Retained;
use objc2_avf_audio::{
    AVAudioBuffer, AVAudioCommonFormat, AVAudioConverter, AVAudioConverterInputStatus, AVAudioConverterOutputStatus,
    AVAudioFormat, AVAudioPCMBuffer,
};
use trail_ios_toolchain::native::pooled;

use super::support::SoundError;

pub(super) fn float_format(sample_rate: u32, channels: u32) -> Option<Retained<AVAudioFormat>> {
    // SAFETY: plain values; an unsupported combination returns nil.
    unsafe {
        AVAudioFormat::initWithCommonFormat_sampleRate_channels_interleaved(
            AVAudioFormat::alloc(),
            AVAudioCommonFormat::PCMFormatFloat32,
            f64::from(sample_rate),
            channels,
            true,
        )
    }
}

/// Converts `input` into `output`: the converter asks for input synchronously, inside the call, and
/// gets this one buffer, then no more for now.
pub(super) fn convert_once(
    converter: &AVAudioConverter,
    input: Retained<AVAudioBuffer>,
    output: &AVAudioPCMBuffer,
    failure: &str,
) -> Result<AVAudioConverterOutputStatus, SoundError> {
    let supplied = Cell::new(false);
    let block = RcBlock::new(move |_packets: u32, status: NonNull<AVAudioConverterInputStatus>| {
        let first = !supplied.replace(true);
        let answer = if first { AVAudioConverterInputStatus::HaveData } else { AVAudioConverterInputStatus::NoDataNow };
        // SAFETY: the converter hands a valid place for the answer for the length of the call.
        unsafe { status.write(answer) };
        if first { Retained::as_ptr(&input).cast_mut() } else { ptr::null_mut::<AVAudioBuffer>() }
    });
    let mut error = None;
    // SAFETY: both buffers have the formats the converter was made with, and the block is alive for
    // the whole call, which is the only time it runs.
    let status = unsafe {
        converter.convertToBuffer_error_withInputFromBlock(output, Some(&mut error), RcBlock::as_ptr(&block))
    };
    if status == AVAudioConverterOutputStatus::Error {
        return Err(error.map_or_else(|| SoundError::new(failure), |error| SoundError::of(&error)));
    }
    Ok(status)
}

/// The interleaved Float32 samples a buffer of `channels` holds.
pub(super) fn float_samples(buffer: &AVAudioPCMBuffer, channels: u32) -> Vec<f32> {
    // SAFETY: an interleaved buffer has one data pointer holding `frameLength` frames of `channels`
    // floats, alive as long as the buffer.
    unsafe {
        let frames = buffer.frameLength() as usize;
        let data = buffer.audioBufferList().as_ref().mBuffers[0].mData.cast::<f32>();
        if frames == 0 || data.is_null() {
            return Vec::new();
        }
        std::slice::from_raw_parts(data, frames * channels as usize).to_vec()
    }
}

pub(crate) struct PcmConverter {
    converter: Retained<AVAudioConverter>,
    input: Retained<AVAudioFormat>,
    output: Retained<AVAudioFormat>,
    input_rate: u32,
    input_frame_bytes: usize,
    output_rate: u32,
    output_channels: u32,
}

// SAFETY: the converter and its formats are only used by one caller at a time, behind the writer's
// mutex.
unsafe impl Send for PcmConverter {}

impl PcmConverter {
    pub fn new(
        float: bool,
        sample_rate: u32,
        channels: u32,
        output_rate: u32,
        output_channels: u32,
    ) -> Result<Self, SoundError> {
        pooled(|| {
            let (format, sample_bytes) = if float {
                (AVAudioCommonFormat::PCMFormatFloat32, 4)
            } else {
                (AVAudioCommonFormat::PCMFormatInt16, 2)
            };
            // SAFETY: plain values; an unsupported combination returns nil.
            let input = unsafe {
                AVAudioFormat::initWithCommonFormat_sampleRate_channels_interleaved(
                    AVAudioFormat::alloc(),
                    format,
                    f64::from(sample_rate),
                    channels,
                    true,
                )
            }
            .ok_or_else(|| {
                SoundError::new(format!("unsupported input format {sample_rate} Hz, {channels} channels"))
            })?;
            let output = float_format(output_rate, output_channels)
                .ok_or_else(|| SoundError::new("no 48 kHz stereo output format"))?;
            // SAFETY: two live formats; an impossible conversion returns nil.
            let converter =
                unsafe { AVAudioConverter::initFromFormat_toFormat(AVAudioConverter::alloc(), &input, &output) }
                    .ok_or_else(|| {
                        SoundError::new(format!("no converter for {sample_rate} Hz, {channels} channels"))
                    })?;
            Ok(Self {
                converter,
                input,
                output,
                input_rate: sample_rate,
                input_frame_bytes: sample_bytes * channels as usize,
                output_rate,
                output_channels,
            })
        })
    }

    /// Converts `frames` frames of `bytes`; the converter keeps what it needs for the next call.
    pub fn convert(&mut self, bytes: &[u8], frames: usize) -> Result<Vec<f32>, SoundError> {
        pooled(|| {
            // SAFETY: a live format and a capacity; a failed allocation returns nil.
            let input = unsafe {
                AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(AVAudioPCMBuffer::alloc(), &self.input, frames as u32)
            }
            .ok_or_else(|| SoundError::new("could not allocate the input buffer"))?;
            let length = bytes.len().min(frames * self.input_frame_bytes);
            // SAFETY: the buffer has room for `frames` interleaved frames in its one data pointer,
            // and `length` is no more than that nor than the source.
            unsafe {
                input.setFrameLength(frames as u32);
                let data = input.mutableAudioBufferList().as_ref().mBuffers[0].mData.cast::<u8>();
                if !data.is_null() {
                    ptr::copy_nonoverlapping(bytes.as_ptr(), data, length);
                }
            }
            let capacity = frames * self.output_rate as usize / self.input_rate as usize + 64;
            // SAFETY: a live format and a capacity; a failed allocation returns nil.
            let output = unsafe {
                AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(
                    AVAudioPCMBuffer::alloc(),
                    &self.output,
                    capacity as u32,
                )
            }
            .ok_or_else(|| SoundError::new("could not allocate the output buffer"))?;
            let input = Retained::into_super(input);
            convert_once(&self.converter, input, &output, "the converter failed")?;
            Ok(float_samples(&output, self.output_channels))
        })
    }
}
