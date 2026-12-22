//! The level of the Mac's microphone as a device hears it.

use std::sync::{Arc, Mutex, PoisonError};

/// A tenth of a second at 48 kHz.
const WINDOW: usize = 4_800;
const FLOOR_DECIBELS: f64 = -60.0;

#[derive(Default)]
struct Window {
    sum: f64,
    count: usize,
}

/// Fed headerless mono signed 16-bit PCM at 48 kHz in capture order, it gives one reading in 0...1
/// every tenth of a second (the RMS from -60 dBFS, silence, to 0 dBFS), so the level a client
/// shows moves with the voice without flooding it.
pub struct MicrophoneLevelMeter {
    current: Mutex<Window>,
    on_level: Arc<dyn Fn(f64) + Send + Sync>,
}

impl MicrophoneLevelMeter {
    pub fn new(on_level: Arc<dyn Fn(f64) + Send + Sync>) -> Self {
        Self { current: Mutex::default(), on_level }
    }

    pub fn feed(&self, pcm: &[u8]) {
        let mut readings = Vec::new();
        {
            let mut window = self.current.lock().unwrap_or_else(PoisonError::into_inner);
            for bytes in pcm.chunks_exact(2) {
                let sample = f64::from(i16::from_le_bytes([bytes[0], bytes[1]])) / 32_768.0;
                window.sum += sample * sample;
                window.count += 1;
                if window.count == WINDOW {
                    readings.push(Self::level((window.sum / window.count as f64).sqrt()));
                    *window = Window::default();
                }
            }
        }
        readings.into_iter().for_each(|reading| (self.on_level)(reading));
    }

    fn level(rms: f64) -> f64 {
        if rms <= 0.0 {
            return 0.0;
        }
        let decibels = 20.0 * rms.log10();
        ((decibels - FLOOR_DECIBELS) / -FLOOR_DECIBELS).clamp(0.0, 1.0)
    }
}
