//! PCM of a source's channels to the channels of the file.

use super::SoundError;

/// The Android sources send 48 kHz, the file's rate; another rate is refused.
pub(crate) struct PcmConverter {
    is_float: bool,
    channels: usize,
    output_channels: usize,
}

impl PcmConverter {
    pub fn new(
        is_float: bool,
        sample_rate: u32,
        channels: u32,
        output_rate: u32,
        output_channels: u32,
    ) -> Result<Self, SoundError> {
        if sample_rate != output_rate || channels == 0 {
            return Err(SoundError::new(format!("sound of {sample_rate} Hz and {channels} channels is not converted")));
        }
        Ok(Self { is_float, channels: channels as usize, output_channels: output_channels as usize })
    }

    /// Each output channel takes the input channel of its number, or the last one there is.
    pub fn convert(&mut self, bytes: &[u8], _frames: usize) -> Result<Vec<f32>, SoundError> {
        let samples: Vec<f32> = if self.is_float {
            bytes.chunks_exact(4).map(|b| f32::from_ne_bytes([b[0], b[1], b[2], b[3]])).collect()
        } else {
            bytes.chunks_exact(2).map(|b| f32::from(i16::from_ne_bytes([b[0], b[1]])) / 32_768.0).collect()
        };
        let channels = self.channels;
        let frames = samples.chunks_exact(channels);
        Ok(frames.flat_map(|frame| (0..self.output_channels).map(move |c| frame[c.min(channels - 1)])).collect())
    }
}
