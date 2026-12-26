//! Decodes AAC-ELD access units to interleaved Float32.

use std::ptr::{self, NonNull};

use objc2::AnyThread;
use objc2::rc::Retained;
use objc2_avf_audio::{
    AVAudioCompressedBuffer, AVAudioConverter, AVAudioConverterOutputStatus, AVAudioFormat, AVAudioPCMBuffer,
};
use objc2_core_audio_types::{AudioStreamPacketDescription, kAudioFormatMPEG4AAC_ELD};
use objc2_foundation::NSData;
use trail_ios_toolchain::native::pooled;

use super::pcm_converter::{convert_once, float_format, float_samples};
use super::support::{SoundError, compressed_description};

pub(crate) struct EldDecoder {
    converter: Retained<AVAudioConverter>,
    input: Retained<AVAudioFormat>,
    output: Retained<AVAudioFormat>,
    audio_specific_config: Vec<u8>,
    sample_rate: u32,
    channels: u32,
}

// SAFETY: the converter and its formats are only used under the meter's mutex.
unsafe impl Send for EldDecoder {}

impl EldDecoder {
    pub fn new(
        audio_specific_config: &[u8],
        sample_rate: u32,
        channels: u32,
        frames_per_packet: u32,
    ) -> Result<Self, SoundError> {
        pooled(|| {
            let failure = || SoundError::new("The sound decoder could not be created.");
            let mut description =
                compressed_description(kAudioFormatMPEG4AAC_ELD, sample_rate, channels, frames_per_packet);
            // SAFETY: a live description; an unsupported one returns nil.
            let input = unsafe {
                AVAudioFormat::initWithStreamDescription(AVAudioFormat::alloc(), NonNull::from(&mut description))
            }
            .ok_or_else(failure)?;
            let output = float_format(sample_rate, channels).ok_or_else(failure)?;
            // SAFETY: two live formats; an impossible conversion returns nil.
            let converter =
                unsafe { AVAudioConverter::initFromFormat_toFormat(AVAudioConverter::alloc(), &input, &output) }
                    .ok_or_else(failure)?;
            // SAFETY: the converter copies the cookie.
            unsafe { converter.setMagicCookie(Some(&NSData::with_bytes(audio_specific_config))) };
            Ok(Self {
                converter,
                input,
                output,
                audio_specific_config: audio_specific_config.to_vec(),
                sample_rate,
                channels,
            })
        })
    }

    /// Whether this decoder is the one for such a stream.
    pub fn decodes(&self, audio_specific_config: &[u8], sample_rate: u32, channels: u32) -> bool {
        self.audio_specific_config == audio_specific_config
            && self.sample_rate == sample_rate
            && self.channels == channels
    }

    /// The unit's PCM, or `None` while the decoder still primes.
    pub fn decode(&mut self, payload: &[u8], frames_per_packet: u32) -> Result<Option<Vec<f32>>, SoundError> {
        if payload.is_empty() {
            return Err(SoundError::new("A sound unit did not decode."));
        }
        pooled(|| {
            // SAFETY: a compressed format, one packet, and that packet's size.
            let compressed = unsafe {
                AVAudioCompressedBuffer::initWithFormat_packetCapacity_maximumPacketSize(
                    AVAudioCompressedBuffer::alloc(),
                    &self.input,
                    1,
                    payload.len() as isize,
                )
            };
            // SAFETY: the buffer was made for one packet of exactly this many bytes, and has one
            // packet description when the format needs them.
            unsafe {
                ptr::copy_nonoverlapping(payload.as_ptr(), compressed.data().as_ptr().cast::<u8>(), payload.len());
                compressed.setByteLength(payload.len() as u32);
                compressed.setPacketCount(1);
                let descriptions = compressed.packetDescriptions();
                if !descriptions.is_null() {
                    descriptions.write(AudioStreamPacketDescription {
                        mStartOffset: 0,
                        mVariableFramesInPacket: 0,
                        mDataByteSize: payload.len() as u32,
                    });
                }
            }
            // SAFETY: a live format and a capacity; a failed allocation returns nil.
            let samples = unsafe {
                AVAudioPCMBuffer::initWithPCMFormat_frameCapacity(
                    AVAudioPCMBuffer::alloc(),
                    &self.output,
                    frames_per_packet.max(1),
                )
            }
            .ok_or_else(|| SoundError::new("The sound decoder had no room for a unit."))?;
            let input = Retained::into_super(compressed);
            let status = convert_once(&self.converter, input, &samples, "A sound unit did not decode.")?;
            if status == AVAudioConverterOutputStatus::EndOfStream {
                return Ok(None);
            }
            let decoded = float_samples(&samples, self.channels);
            Ok((!decoded.is_empty()).then_some(decoded))
        })
    }
}
