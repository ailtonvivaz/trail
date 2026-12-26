//! The Mac's microphone on its way to Trail Microphone: one writer (the capture queue) and one
//! reader (Core Audio's real-time thread), with no locks and no allocation on the reader's side.
//! The reader skips ahead when audio builds up, so the app hears the Mac with little delay; the
//! writer drops what does not fit when the reader stalls.

use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};

pub struct LiveAudioRing {
    /// The bits of each sample. Written only by `write` and read only by `take`, ordered by
    /// `written` and `consumed`.
    storage: Box<[AtomicU32]>,
    written: AtomicUsize,
    consumed: AtomicUsize,
}

impl Default for LiveAudioRing {
    fn default() -> Self {
        Self::new()
    }
}

impl LiveAudioRing {
    /// About a third of a second at 48 kHz; a power of two.
    pub const CAPACITY: usize = 16_384;
    /// The most audio the reader lets wait, about 60 ms; it skips to half of it beyond that.
    pub const MAXIMUM_LAG: usize = 2_880;

    pub fn new() -> Self {
        Self {
            storage: (0..Self::CAPACITY).map(|_| AtomicU32::new(0)).collect(),
            written: AtomicUsize::new(0),
            consumed: AtomicUsize::new(0),
        }
    }

    /// Empties the ring. Only while neither side runs.
    pub fn reset(&self) {
        self.written.store(0, Ordering::Release);
        self.consumed.store(0, Ordering::Release);
    }

    /// Headerless mono signed 16-bit little-endian PCM.
    pub fn write(&self, pcm: &[u8]) {
        let start = self.written.load(Ordering::Relaxed);
        let free = Self::CAPACITY - (start - self.consumed.load(Ordering::Acquire));
        let count = (pcm.len() / 2).min(free);
        if count == 0 {
            return;
        }
        for (index, bytes) in pcm.chunks_exact(2).take(count).enumerate() {
            let sample = f32::from(i16::from_le_bytes([bytes[0], bytes[1]])) / 32_768.0;
            self.storage[(start + index) & (Self::CAPACITY - 1)].store(sample.to_bits(), Ordering::Relaxed);
        }
        self.written.store(start + count, Ordering::Release);
    }

    /// Fills `frames` interleaved frames of `out`, silence where no audio has arrived.
    pub fn take(&self, out: &mut [f32], frames: usize, channels: usize) {
        let end = self.written.load(Ordering::Acquire);
        let mut start = self.consumed.load(Ordering::Relaxed);
        if end - start > Self::MAXIMUM_LAG {
            start = end - Self::MAXIMUM_LAG / 2;
        }
        let available = frames.min(end - start);
        for (frame, samples) in out.chunks_exact_mut(channels.max(1)).take(frames).enumerate() {
            let value = if frame < available {
                f32::from_bits(self.storage[(start + frame) & (Self::CAPACITY - 1)].load(Ordering::Relaxed))
            } else {
                0.0
            };
            samples.fill(value);
        }
        self.consumed.store(start + available, Ordering::Release);
    }
}
