#![cfg(target_os = "macos")]

use trail_ios_microphone::LiveAudioRing;

fn pcm(samples: &[i16]) -> Vec<u8> {
    samples.iter().flat_map(|sample| sample.to_le_bytes()).collect()
}

fn take(ring: &LiveAudioRing, frames: usize, channels: usize) -> Vec<f32> {
    let mut out = vec![f32::NAN; frames * channels];
    ring.take(&mut out, frames, channels);
    out
}

#[test]
fn audio_comes_out_in_order_on_every_channel_then_silence() {
    let ring = LiveAudioRing::new();
    ring.write(&pcm(&[16_384, -16_384, 8_192]));
    assert_eq!(take(&ring, 2, 2), [0.5, 0.5, -0.5, -0.5]);
    assert_eq!(take(&ring, 3, 1), [0.25, 0.0, 0.0]);
}

#[test]
fn audio_that_builds_up_past_the_lag_is_skipped() {
    let ring = LiveAudioRing::new();
    let count = LiveAudioRing::MAXIMUM_LAG + 100;
    let samples: Vec<i16> = (0..count).map(|index| (index + 1) as i16).collect();
    ring.write(&pcm(&samples));
    let out = take(&ring, LiveAudioRing::CAPACITY, 1);
    assert_eq!(out.iter().filter(|sample| **sample != 0.0).count(), LiveAudioRing::MAXIMUM_LAG / 2);
    let newest_kept = (count - LiveAudioRing::MAXIMUM_LAG / 2 + 1) as f32 / 32_768.0;
    assert_eq!(out[0], newest_kept, "The newest audio is kept.");
}

#[test]
fn a_writer_ahead_of_a_stalled_reader_drops_what_does_not_fit() {
    let ring = LiveAudioRing::new();
    ring.write(&pcm(&vec![1; LiveAudioRing::CAPACITY]));
    ring.write(&pcm(&[2; 10]));
    ring.reset();
    assert_eq!(take(&ring, 4, 1), [0.0; 4]);
}
