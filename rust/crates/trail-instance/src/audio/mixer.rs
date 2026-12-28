//! Mix independent app streams on the recording timeline. Only occupied 10 ms windows
//! allocate samples. The common AAC writer fills gaps between them with silence.
use super::Packet;
use crate::invalid_reply;
use std::collections::BTreeMap;
use trail_base::TrailResult;

pub(super) const RATE: u32 = 48_000;
const WINDOW: u64 = 480;
const SECOND: i128 = 1_000_000_000;
const MAX_STREAMS: usize = 32;

pub(super) fn frames(ns: u64) -> u64 {
    (u128::from(ns) * u128::from(RATE) / 1_000_000_000) as u64
}

pub(super) fn nanos(frames: u64) -> u64 {
    (u128::from(frames) * 1_000_000_000 / u128::from(RATE)) as u64
}

#[derive(Default)]
pub(super) struct Mixer {
    next: BTreeMap<u64, i128>,
    windows: BTreeMap<u64, Box<[[f32; 2]; WINDOW as usize]>>,
    written: u64,
}

impl Mixer {
    pub fn add(&mut self, packet: Packet, offset: i128, now: u64) -> TrailResult<()> {
        let channels = packet.channels as usize;
        if !(1..=2).contains(&channels)
            || !(8_000..=192_000).contains(&packet.sample_rate)
            || !packet.pcm.len().is_multiple_of(2 * channels)
            || !(1..=4096).contains(&(packet.pcm.len() / (2 * channels)))
            || offset.abs_diff(i128::from(now)) > 5_000_000_000
        {
            return Err(invalid_reply("app_audio_format"));
        }
        let count = packet.pcm.len() / (2 * channels);
        let duration = (count as i128 * SECOND + i128::from(packet.sample_rate / 2)) / i128::from(packet.sample_rate);
        if self.next.len() >= MAX_STREAMS && !self.next.contains_key(&packet.stream) {
            self.next.retain(|_, end| *end >= offset - SECOND);
            if self.next.len() >= MAX_STREAMS {
                return Err(invalid_reply("app_audio_streams"));
            }
        }
        // Join consecutive writes despite callback jitter. Keep the fractional output
        // frame across packets, including at 44.1 kHz.
        let next = self.next.entry(packet.stream).or_insert(offset);
        let tolerance = (duration / 2).min(10_000_000);
        let start = if (*next - offset).abs() <= tolerance { *next } else { offset };
        *next = start + duration;
        if *next <= 0 {
            return Ok(());
        }
        let first = frames(start.max(0) as u64).max(self.written);
        let limit = frames(*next as u64);
        let read = |frame: usize, channel: usize| {
            let index = 2 * (frame * channels + channel.min(channels - 1));
            f32::from(i16::from_le_bytes([packet.pcm[index], packet.pcm[index + 1]])) / 32768.0
        };
        let mut frame = first;
        while frame < limit {
            let base = frame / WINDOW * WINDOW;
            let samples = self.windows.entry(base).or_insert_with(|| Box::new([[0.; 2]; WINDOW as usize]));
            while frame < limit.min(base + WINDOW) {
                let position = (i128::from(nanos(frame)) - start).max(0) * i128::from(packet.sample_rate);
                let left = ((position / SECOND) as usize).min(count - 1);
                let right = (left + 1).min(count - 1);
                let fraction = (position % SECOND) as f32 / 1e9;
                for (ch, value) in samples[(frame - base) as usize].iter_mut().enumerate() {
                    let a = read(left, ch);
                    *value += a + (read(right, ch) - a) * fraction;
                }
                frame += 1;
            }
        }
        Ok(())
    }

    pub fn flush(&mut self, end: u64, last: bool, mut write: impl FnMut(u64, Vec<u8>)) {
        while let Some(&base) = self.windows.keys().next() {
            if base >= end || (!last && base + WINDOW > end) {
                break;
            }
            let Some((_, samples)) = self.windows.pop_first() else { break };
            let count = WINDOW.min(end - base);
            let bytes =
                samples[..count as usize].iter().flatten().flat_map(|v| v.clamp(-1., 1.).to_le_bytes()).collect();
            write(base, bytes);
            self.written = base + count;
        }
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    fn packet(stream: u64, rate: u32, count: usize, pair: &[i16]) -> Packet {
        Packet {
            stream,
            host_nanoseconds: 0,
            sample_rate: rate,
            channels: pair.len() as u32,
            pcm: pair.iter().cycle().take(count * pair.len()).flat_map(|v| v.to_le_bytes()).collect(),
        }
    }

    #[test]
    fn mixes_mono_and_stereo_at_their_presentation_times_and_trims_at_stop() {
        let mut mixer = Mixer::default();
        mixer.add(packet(8, RATE, 480, &[16384, -16384]), 10_000_000, 0).unwrap();
        mixer.add(packet(2, 44100, 882, &[24576]), 0, 0).unwrap();
        let mut data = vec![];
        mixer.flush(720, false, |base, block| data.push((base, block)));
        assert_eq!(data.len(), 1);
        assert_eq!(data[0], (0, 0.75_f32.to_le_bytes().repeat(960)));
        mixer.flush(720, true, |base, block| data.push((base, block)));
        let pair = [1_f32.to_le_bytes(), 0.25_f32.to_le_bytes()].concat();
        assert_eq!(data[1], (480, pair.repeat(240)));
    }

    #[test]
    fn never_replays_pre_roll_or_admits_unbounded_timestamps_and_bad_formats() {
        let mut mixer = Mixer::default();
        mixer.add(packet(1, RATE, 480, &[32000]), -10_000_000, 0).unwrap();
        assert!(mixer.windows.is_empty());
        assert!(mixer.add(packet(1, RATE, 480, &[100]), 6_000_000_000, 0).is_err());
        assert!(mixer.add(packet(1, RATE, 480, &[1, 2, 3]), 0, 0).is_err());
        assert!(mixer.add(packet(1, 0, 480, &[1]), 0, 0).is_err());
        assert!(mixer.add(packet(1, RATE, 0, &[1]), 0, 0).is_err());
    }

    #[test]
    fn a_long_series_at_44100_has_no_per_packet_drift_or_replayed_frames() {
        let mut mixer = Mixer::default();
        for n in 0..100 {
            let at = n * 1024 * SECOND / 44100;
            mixer.add(packet(1, 44100, 1024, &[2000]), at, at as u64).unwrap();
        }
        let length = 100 * 1024 * 48000 / 44100;
        let mut actual = 0;
        mixer.flush(length, true, |base, samples| {
            assert_eq!(base, actual);
            assert!(samples.chunks_exact(4).all(|x| x == (2000.0_f32 / 32768.0).to_le_bytes()));
            actual += samples.len() as u64 / 8;
        });
        assert_eq!(actual, length);
    }
}
