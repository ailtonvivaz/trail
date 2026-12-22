//! What a sound source hands over: a block of interleaved PCM, or one unit it encoded itself.

use trail_runtime::ScreenVideoStillness;
pub use trail_screen_recording::{ScreenAudioEncodedUnit, ScreenAudioPcmBlock, ScreenAudioSampleFormat};

use crate::screen_audio_writer::ScreenAudioWriter;

pub(crate) fn frame_count(block: &ScreenAudioPcmBlock) -> usize {
    block.samples.len() / (block.format.bytes_per_sample() * (block.channels.max(1) as usize))
}

fn float_samples(bytes: &[u8]) -> impl Iterator<Item = f32> + '_ {
    bytes.chunks_exact(4).map(|b| f32::from_ne_bytes([b[0], b[1], b[2], b[3]]))
}

fn int16_samples(bytes: &[u8]) -> impl Iterator<Item = i16> + '_ {
    bytes.chunks_exact(2).map(|b| i16::from_ne_bytes([b[0], b[1]]))
}

/// The entire packet converted when it needs no mixing or resampling, `None` otherwise. An
/// interrupted source might never deliver another packet to flush a streaming converter.
pub fn direct_stereo_samples(block: &ScreenAudioPcmBlock) -> Option<Vec<f32>> {
    if block.sample_rate != ScreenAudioWriter::OUTPUT_SAMPLE_RATE
        || block.channels != ScreenAudioWriter::OUTPUT_CHANNELS
    {
        return None;
    }
    let count = frame_count(block) * block.channels as usize;
    Some(match block.format {
        ScreenAudioSampleFormat::Float32 => float_samples(&block.samples).take(count).collect(),
        ScreenAudioSampleFormat::Int16 => {
            int16_samples(&block.samples).take(count).map(|sample| f32::from(sample) / 32_768.0).collect()
        }
    })
}

/// Measures a block of the recording's sound whose first frame is at `start_nanoseconds`.
pub(crate) fn measure_block(stillness: &ScreenVideoStillness, block: &ScreenAudioPcmBlock, start_nanoseconds: u64) {
    let channels = block.channels as usize;
    match block.format {
        ScreenAudioSampleFormat::Float32 => {
            let samples: Vec<f32> = float_samples(&block.samples).collect();
            stillness.measure_sound(&samples, channels, block.sample_rate, start_nanoseconds);
        }
        ScreenAudioSampleFormat::Int16 => {
            let samples: Vec<i16> = int16_samples(&block.samples).collect();
            stillness.measure_sound_pcm16(&samples, channels, block.sample_rate, start_nanoseconds);
        }
    }
}

/// Wraps an AudioSpecificConfig into the MPEG-4 elementary stream descriptor ("esds" payload) Core
/// Audio takes as the magic cookie of an AAC format.
pub struct ScreenAudioMagicCookie;

impl ScreenAudioMagicCookie {
    pub fn esds(audio_specific_config: &[u8]) -> Vec<u8> {
        // DecoderSpecificInfo (tag 5) inside DecoderConfigDescriptor (tag 4) inside ES_Descriptor
        // (tag 3). Every length here is below 128, so each fits one byte.
        let mut decoder_config = vec![0x40, 0x15, 0x00, 0x00, 0x00]; // AAC, audio stream, buffer size 0
        decoder_config.extend_from_slice(&[0; 8]); // max and average bit rate unknown
        decoder_config.extend_from_slice(&[0x05, audio_specific_config.len() as u8]);
        decoder_config.extend_from_slice(audio_specific_config);
        let mut descriptor = vec![0x00, 0x00, 0x00]; // ES_ID 0, no flags
        descriptor.extend_from_slice(&[0x04, decoder_config.len() as u8]);
        descriptor.extend_from_slice(&decoder_config);
        descriptor.extend_from_slice(&[0x06, 0x01, 0x02]); // SLConfigDescriptor
        let mut esds = vec![0x03, descriptor.len() as u8];
        esds.extend_from_slice(&descriptor);
        esds
    }
}
