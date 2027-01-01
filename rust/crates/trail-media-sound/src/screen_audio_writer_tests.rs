use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use async_trait::async_trait;
use bytes::Bytes;
use trail_base::RuntimeClock;
use trail_runtime::{
    ScreenAudioCodec, ScreenAudioGap, ScreenAudioTrack, ScreenVideoRequest, ScreenVideoSound,
    ScreenVideoSoundUnavailableReason, ScreenVideoTimeline,
};

use super::ScreenAudioWriter;
use crate::native::{duration_seconds, read_sound};
#[cfg(not(target_os = "macos"))]
use crate::screen_audio_block::ScreenAudioEncodedUnit;
use crate::screen_audio_block::{ScreenAudioPcmBlock, ScreenAudioSampleFormat};

const RATE: u32 = 48_000;
/// The Mac also converts the rate.
const TONE_RATE: u32 = if cfg!(target_os = "macos") { 44_100 } else { RATE };
const ZERO: u64 = 5_000_000_000;
const SECOND: u64 = 1_000_000_000;

struct AudioClock(AtomicU64);

impl AudioClock {
    fn set(&self, now: u64) {
        self.0.store(now, Ordering::SeqCst);
    }
}

#[async_trait]
impl RuntimeClock for AudioClock {
    fn now(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }

    async fn sleep_until(&self, _deadline_nanoseconds: u64) {}
}

/// A writer whose host uptime and recording clock agree to the nanosecond.
fn make_writer(directory: &Path, now: u64) -> (ScreenAudioWriter, Arc<AudioClock>) {
    let timeline = ScreenVideoTimeline::new(directory.join(ScreenVideoRequest::TIMELINE_FILENAME), ZERO)
        .expect("the timeline is created");
    let clock = Arc::new(AudioClock(AtomicU64::new(now)));
    let host = clock.clone();
    let writer =
        ScreenAudioWriter::new(directory, &timeline, clock.clone(), None).with_host_clock(Arc::new(move || host.now()));
    (writer, clock)
}

fn tone(seconds: f64, host_nanoseconds: u64) -> ScreenAudioPcmBlock {
    let rate = TONE_RATE;
    let frames = (f64::from(rate) * seconds) as usize;
    let samples: Vec<u8> = (0..frames)
        .flat_map(|index| {
            let phase = 2.0 * std::f64::consts::PI * 440.0 * index as f64 / f64::from(rate);
            ((8_000.0 * phase.sin()) as i16).to_ne_bytes()
        })
        .collect();
    ScreenAudioPcmBlock {
        samples: Bytes::from(samples),
        format: ScreenAudioSampleFormat::Int16,
        sample_rate: rate,
        channels: 1,
        host_nanoseconds,
    }
}

fn silent_block(format: ScreenAudioSampleFormat, host_nanoseconds: u64) -> ScreenAudioPcmBlock {
    ScreenAudioPcmBlock {
        samples: Bytes::from(vec![0_u8; 4_800 * 2 * format.bytes_per_sample()]),
        format,
        sample_rate: RATE,
        channels: 2,
        host_nanoseconds,
    }
}

/// Root mean square of the decoded file's samples between `start` and `end` seconds (both
/// channels).
fn rms(file: &Path, start: f64, end: f64) -> f64 {
    let mut sum = 0.0;
    let mut count = 0_usize;
    read_sound(file, |chunk| {
        let samples = chunk.samples.expect("the samples are readable");
        for (frame, values) in samples.chunks_exact(chunk.channels).enumerate() {
            let at = chunk.at_nanoseconds as f64 / 1e9 + frame as f64 / f64::from(chunk.sample_rate);
            if at >= start && at < end {
                sum += values.iter().map(|&value| f64::from(value) * f64::from(value)).sum::<f64>();
                count += values.len();
            }
        }
        Ok(())
    })
    .expect("the file is read");
    if count == 0 { 0.0 } else { (sum / count as f64).sqrt() }
}

fn recorded(sound: ScreenVideoSound) -> ScreenAudioTrack {
    match sound {
        ScreenVideoSound::Recorded(track) => track,
        other => panic!("expected a recorded track, got {other:?}"),
    }
}

fn gap(start_nanoseconds: u64, duration_nanoseconds: u64) -> ScreenAudioGap {
    ScreenAudioGap { start_nanoseconds, duration_nanoseconds }
}

#[tokio::test]
async fn pcm_with_a_gap_and_a_short_tail_becomes_one_aac_file_as_long_as_the_video() {
    let directory = tempfile::tempdir().expect("a directory");
    let (writer, _) = make_writer(directory.path(), ZERO + 10 * SECOND);

    // 0.0-0.5 s of a tone (mono Int16 at 44.1 kHz: converted, upmixed), then nothing until 2.0 s,
    // then 0.5 s more. The video lasts 4 s.
    writer.append_pcm(tone(0.5, ZERO));
    writer.append_pcm(tone(0.5, ZERO + 2 * SECOND));
    let sound = writer.finish(4 * SECOND).await;
    let again = writer.finish(9 * SECOND).await;
    assert_eq!(sound, again);

    let track = recorded(sound);
    assert_eq!(track.file, "audio.m4a");
    assert_eq!(track.codec, ScreenAudioCodec::Aac);
    assert_eq!(track.sample_rate, 48_000);
    assert_eq!(track.channels, 2);
    assert_eq!(track.start_nanoseconds, 0);
    assert_eq!(track.gaps, None);
    assert_eq!(track.gaps_truncated, None);
    assert!(track.byte_count > 0);
    // The track covers the whole video: lead-in, gap and tail are silence.
    assert!(track.duration_nanoseconds + 60_000_000 >= 4 * SECOND);
    assert!((duration_seconds(&directory.path().join("audio.m4a")) - 4.0).abs() < 0.1);
}

#[tokio::test]
async fn sound_that_starts_after_a_long_silent_stretch_is_in_the_file_at_its_time() {
    let directory = tempfile::tempdir().expect("a directory");
    let (writer, _) = make_writer(directory.path(), ZERO + 90 * SECOND);

    // Nothing for 60 s, then 1 s of tone in 100 ms blocks, as a tap delivers it. The video lasts
    // 62 s.
    for index in 0..10 {
        writer.append_pcm(tone(0.1, ZERO + 60 * SECOND + index * 100_000_000));
    }
    let track = recorded(writer.finish(62 * SECOND).await);

    assert!(track.duration_nanoseconds + 60_000_000 >= 62 * SECOND);
    let file = directory.path().join("audio.m4a");
    assert!(rms(&file, 10.0, 59.0) < 0.001);
    assert!(rms(&file, 60.2, 60.8) > 0.05);
}

/// On a Mac the system writes the file.
#[cfg(not(target_os = "macos"))]
#[tokio::test]
async fn the_packets_of_an_iphone_are_in_the_file_as_they_came() {
    let directory = tempfile::tempdir().expect("a directory");
    let (writer, _) = make_writer(directory.path(), ZERO + 10 * SECOND);
    let configuration = Bytes::from_static(&[0xF8, 0xE6, 0x50, 0x00]);
    let packets: Vec<Bytes> = (0..50_u8).map(|index| Bytes::from(vec![index; 20 + usize::from(index)])).collect();
    for (index, packet) in packets.iter().enumerate() {
        let at = ZERO + SECOND / 4 + index as u64 * 10_000_000;
        writer.append_encoded(ScreenAudioEncodedUnit::new(packet.clone(), configuration.clone(), at));
    }
    let track = recorded(writer.finish(SECOND).await);

    assert_eq!(track.codec, ScreenAudioCodec::AacEld);
    assert_eq!((track.start_nanoseconds, track.duration_nanoseconds), (SECOND / 4, SECOND / 2));
    let file = std::fs::read(directory.path().join(&track.file)).expect("the file is read");
    let has = |bytes: &[u8]| file.windows(bytes.len()).any(|window| window == bytes);
    assert!(has(&packets.concat()));
    assert!(has(&configuration));
    // 50 packets of 480 frames.
    assert!(has(b"stts\0\0\0\0\0\0\0\x01\0\0\0\x32\0\0\x01\xe0"));
}

#[tokio::test]
async fn a_source_that_never_delivers_still_yields_silence_for_the_videos_length() {
    let directory = tempfile::tempdir().expect("a directory");
    let (writer, _) = make_writer(directory.path(), ZERO);
    let track = recorded(writer.finish(SECOND).await);
    assert!(track.duration_nanoseconds >= 950_000_000);
}

#[tokio::test]
async fn an_empty_replacement_stream_keeps_the_previous_samples_without_extending_them() {
    let directory = tempfile::tempdir().expect("a directory");
    let (writer, clock) = make_writer(directory.path(), ZERO);
    writer.expect_pcm();
    writer.append_pcm(silent_block(ScreenAudioSampleFormat::Float32, ZERO));
    clock.set(ZERO + 200_000_000);
    writer.suspend();
    clock.set(ZERO + 500_000_000);
    writer.resume();
    writer.expect_pcm();

    let track = recorded(writer.finish(SECOND).await);
    assert_eq!(track.duration_nanoseconds, 100_000_000);
    assert_eq!(track.gaps, Some(vec![gap(200_000_000, 800_000_000)]));
}

#[tokio::test]
async fn a_session_can_end_before_the_first_sample_opens_the_track() {
    for (requires_samples, failed, gap_duration) in [
        (false, false, 300_000_000), // A tap can be quiet after it attaches.
        (true, false, 500_000_000),  // A packet stream must actually resume.
        (true, true, 600_000_000),   // The stream failed before the session ended.
    ] {
        let directory = tempfile::tempdir().expect("a directory");
        let (writer, clock) = make_writer(directory.path(), ZERO);
        if requires_samples {
            writer.expect_pcm();
        }
        if failed {
            clock.set(ZERO + 100_000_000);
            writer.mark_interrupted();
        }
        clock.set(ZERO + 200_000_000);
        writer.suspend();
        clock.set(ZERO + 500_000_000);
        writer.resume();
        if requires_samples {
            writer.expect_pcm();
        }
        clock.set(ZERO + 800_000_000);
        writer.append_pcm(silent_block(ScreenAudioSampleFormat::Int16, ZERO + 700_000_000));

        let track = recorded(writer.finish(SECOND).await);
        assert_eq!(track.duration_nanoseconds, SECOND);
        let start = if failed { 100_000_000 } else { 200_000_000 };
        assert_eq!(track.gaps, Some(vec![gap(start, gap_duration)]));
    }
}

#[tokio::test]
async fn an_abandoned_writer_reports_its_reason_and_leaves_no_file() {
    let directory = tempfile::tempdir().expect("a directory");
    let (writer, _) = make_writer(directory.path(), ZERO);
    writer.abandon(ScreenVideoSoundUnavailableReason::PermissionDenied);
    writer.append_pcm(tone(0.1, ZERO));
    let sound = writer.finish(SECOND).await;
    assert_eq!(sound, ScreenVideoSound::Unavailable(ScreenVideoSoundUnavailableReason::PermissionDenied));
    assert!(!directory.path().join("audio.m4a").exists());
}

#[tokio::test]
async fn a_source_let_go_with_its_session_does_not_end_the_sound() {
    let directory = tempfile::tempdir().expect("a directory");
    let (writer, clock) = make_writer(directory.path(), ZERO + 1_500_000_000);

    writer.append_pcm(tone(1.0, ZERO));
    writer.suspend();
    writer.mark_interrupted();
    writer.abandon(ScreenVideoSoundUnavailableReason::CaptureFailed);
    clock.set(ZERO + 3 * SECOND);
    writer.resume();
    clock.set(ZERO + 5_500_000_000);
    writer.append_pcm(tone(1.0, ZERO + 4 * SECOND));
    writer.mark_interrupted();
    let track = recorded(writer.finish(6 * SECOND).await);

    assert!(track.duration_nanoseconds + 60_000_000 >= 5 * SECOND);
    assert!(track.duration_nanoseconds <= 5_060_000_000);
    assert_eq!(track.gaps, Some(vec![gap(1_500_000_000, 1_500_000_000), gap(5_500_000_000, 500_000_000)]));
    let file = directory.path().join("audio.m4a");
    assert!(rms(&file, 0.2, 0.8) > 0.05);
    assert!(rms(&file, 1.5, 3.5) < 0.001);
    assert!(rms(&file, 4.2, 4.8) > 0.05);
}

#[tokio::test]
async fn cmio_stereo_starts_at_its_host_timestamp_in_the_saved_audio() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/109
    let directory = tempfile::tempdir().unwrap();
    let (writer, _) = make_writer(directory.path(), ZERO + SECOND);
    writer.expect_pcm();
    let samples: Vec<_> = (0..RATE / 2)
        .flat_map(|index| {
            let phase = 2.0 * std::f64::consts::PI * 440.0 * f64::from(index) / f64::from(RATE);
            let channel = ((8_000.0 * phase.sin()) as i16).to_le_bytes();
            [channel, channel].into_iter().flatten()
        })
        .collect();
    writer.append_pcm(ScreenAudioPcmBlock {
        samples: samples.into(),
        format: ScreenAudioSampleFormat::Int16,
        sample_rate: RATE,
        channels: 2,
        host_nanoseconds: ZERO + 320_000_000,
    });
    let track = recorded(writer.finish(SECOND).await);
    assert_eq!((track.codec, track.channels, track.sample_rate), (ScreenAudioCodec::Aac, 2, i64::from(RATE)));
    let file = directory.path().join(track.file);
    assert!(rms(&file, 0.05, 0.25) < 0.001);
    assert!(rms(&file, 0.4, 0.75) > 0.05);
}
