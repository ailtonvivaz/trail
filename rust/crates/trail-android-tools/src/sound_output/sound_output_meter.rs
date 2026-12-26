use trail_tools::SoundOutputActivity;

/// Below this nobody hears it. The same threshold as the simulators' silent output.
const AUDIBLE: f64 = 0.001;
const WINDOW: u64 = 200_000_000;

/// The level of a device's PCM and when it was last audible.
#[derive(Default)]
pub(super) struct SoundOutputMeter {
    peak: f64,
    peak_at: u64,
    heard_at: Option<u64>,
}

impl SoundOutputMeter {
    /// `pcm` is signed 16-bit little-endian.
    pub(super) fn hear(&mut self, pcm: &[u8], now: u64) {
        let (samples, _) = pcm.as_chunks::<2>();
        let loudest = samples.iter().map(|sample| i16::from_le_bytes(*sample).unsigned_abs()).max().unwrap_or(0);
        let level = f64::from(loudest) / 32_768.0;
        if level >= self.peak || now.saturating_sub(self.peak_at) > WINDOW {
            self.peak = level;
            self.peak_at = now;
        }
        if level >= AUDIBLE {
            self.heard_at = Some(now);
        }
    }

    pub(super) fn reading(&self, now: u64) -> SoundOutputActivity {
        let is_recent = now >= self.peak_at && now - self.peak_at <= WINDOW;
        SoundOutputActivity {
            level: Some(if is_recent { self.peak } else { 0.0 }),
            heard_ago: self.heard_at.map(|heard| now.saturating_sub(heard) as f64 / 1_000_000_000.0),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_peak_lasts_a_moment_and_the_last_sound_is_remembered() {
        let second = 1_000_000_000;
        let mut meter = SoundOutputMeter::default();
        assert_eq!(meter.reading(second), SoundOutputActivity { level: Some(0.0), heard_ago: None });
        meter.hear(&(-16_384_i16).to_le_bytes(), 2 * second);
        meter.hear(&[0; 4], 2 * second + 1);
        assert_eq!(meter.reading(2 * second), SoundOutputActivity { level: Some(0.5), heard_ago: Some(0.0) });
        assert_eq!(meter.reading(3 * second), SoundOutputActivity { level: Some(0.0), heard_ago: Some(1.0) });
    }
}
