use bytes::Bytes;
use trail_media_sound::{
    ScreenAudioClockMap, ScreenAudioGapPlanner, ScreenAudioLosses, ScreenAudioMagicCookie, ScreenAudioPcmBlock,
    ScreenAudioSampleFormat, direct_stereo_samples,
};
use trail_runtime::ScreenAudioGap;

const RATE: u32 = 48_000;
const ZERO: u64 = 5_000_000_000;

fn gap(start_nanoseconds: u64, duration_nanoseconds: u64) -> ScreenAudioGap {
    ScreenAudioGap { start_nanoseconds, duration_nanoseconds }
}

/// The library that talks to an iPhone stamps its sound with the computer's clock.
#[cfg(target_os = "linux")]
#[test]
fn the_host_clock_is_the_computers_and_not_the_processs() {
    let computer = || {
        let now = rustix::time::clock_gettime(rustix::time::ClockId::Monotonic);
        now.tv_sec as u64 * 1_000_000_000 + now.tv_nsec as u64
    };
    let before = computer();
    let now = trail_media_sound::ScreenAudioHostTime::now();
    assert!(before <= now && now <= computer());
}

#[test]
fn a_host_stamp_converts_through_the_offset_read_with_it() {
    let map = ScreenAudioClockMap::new(ZERO);
    // The recording clock is 3 s ahead of host uptime (the Mac slept); the stamp is 100 ms in the
    // past.
    let now_host = 10_000_000_000;
    let now_recording = 13_000_000_000;
    let offset = map.offset(now_host - 100_000_000, now_host, now_recording);
    // stamp on the recording clock = 12.9 s; zero = 5 s.
    assert_eq!(offset, 7_900_000_000);
}

#[test]
fn a_stamp_before_the_recordings_zero_is_offset_zero() {
    assert_eq!(ScreenAudioClockMap::new(ZERO).offset(1_000, 2_000, 3_000), 0);
}

#[test]
fn a_later_sleep_changes_the_offset_of_later_blocks_only() {
    let map = ScreenAudioClockMap::new(0);
    let before = map.offset(1_000_000_000, 1_000_000_000, 1_000_000_000);
    let after = map.offset(2_000_000_000, 2_000_000_000, 62_000_000_000);
    assert_eq!(before, 1_000_000_000);
    assert_eq!(after, 62_000_000_000);
}

#[test]
fn a_contiguous_block_adds_no_silence_and_jitter_is_not_a_gap() {
    let mut planner = ScreenAudioGapPlanner::new(RATE);
    planner.did_write(4_800); // 100 ms
    assert_eq!(planner.silence_frames(100_000_000), 0);
    assert_eq!(planner.silence_frames(101_500_000), 0);
    // 5 ms late is a gap: 240 frames of silence keep the rest of the track in place.
    assert_eq!(planner.silence_frames(105_000_000), 240);
    assert_eq!(planner.silence_frames(90_000_000), 0);
}

#[test]
fn a_block_past_the_tolerance_opens_a_gap_of_the_missing_frames() {
    let mut planner = ScreenAudioGapPlanner::new(RATE);
    planner.did_write(4_800); // expects next at 100 ms
    // Next block at 600 ms: 500 ms of silence = 24 000 frames.
    assert_eq!(planner.silence_frames(600_000_000), 24_000);
}

#[test]
fn a_first_block_late_in_the_recording_gets_silence_from_zero() {
    assert_eq!(ScreenAudioGapPlanner::new(RATE).silence_frames(2_000_000_000), 96_000);
}

#[test]
fn finish_pads_the_track_up_to_the_videos_end_and_never_trims() {
    let mut planner = ScreenAudioGapPlanner::new(RATE);
    planner.did_write(48_000);
    assert_eq!(planner.padding_frames(3_000_000_000), 96_000);
    assert_eq!(planner.padding_frames(1_000_000_000), 0);
    assert_eq!(planner.padding_frames(500_000_000), 0);
}

#[test]
fn silence_before_a_failure_and_a_quiet_start_after_recovery_are_not_lost_sound() {
    let mut losses = ScreenAudioLosses::new(1_000);
    losses.accepted(50..100);
    losses.interrupt(200_000_000);
    losses.interrupt(300_000_000);
    losses.resume(400_000_000);
    losses.accepted(500..600);
    losses.interrupt(600_000_000);
    assert_eq!(losses.finish(1_000_000_000), Some(vec![gap(200_000_000, 200_000_000), gap(600_000_000, 400_000_000)]));
}

#[test]
fn buffered_samples_bound_a_session_interruption_on_both_sides() {
    let mut losses = ScreenAudioLosses::new(1_000);
    losses.accepted(0..100);
    losses.interrupt(90_000_000);
    losses.accepted(100..110);
    losses.resume(300_000_000);
    losses.accepted(290..400);
    assert_eq!(losses.finish(500_000_000), Some(vec![gap(110_000_000, 180_000_000)]));
}

#[test]
fn another_interruption_before_pcm_returns_leaves_one_continuous_loss() {
    let mut losses = ScreenAudioLosses::new(1_000);
    losses.expect_pcm();
    losses.accepted(0..100);
    losses.interrupt(100_000_000);
    losses.resume(200_000_000);
    losses.dropped(210..220);
    losses.interrupt(300_000_000);
    losses.resume(400_000_000);
    losses.accepted(390..490);
    assert_eq!(losses.finish(500_000_000), Some(vec![gap(100_000_000, 290_000_000)]));
}

#[test]
fn a_tap_whose_only_samples_were_discarded_cannot_report_a_silent_recording() {
    let mut losses = ScreenAudioLosses::new(1_000);
    assert!(losses.permits_silence_only());
    losses.accepted(100..200);
    losses.dropped(100..200);
    assert!(!losses.permits_silence_only());
    assert_eq!(losses.finish(150_000_000), Some(vec![gap(100_000_000, 50_000_000)]));
}

#[test]
fn a_source_that_ends_during_teardown_leaves_no_gap_past_the_last_picture() {
    let mut losses = ScreenAudioLosses::new(RATE);
    losses.accepted(0..4_800);
    losses.interrupt(100_000_000);
    assert_eq!(losses.finish(100_000_000), None);
}

#[test]
fn the_discarded_backlog_precedes_refused_packets_on_the_videos_clock() {
    let mut losses = ScreenAudioLosses::starting_at(RATE, 70_000_000);
    losses.dropped(1_440..1_920);
    losses.dropped(1_920..2_400);
    losses.dropped(480..960);
    losses.dropped(960..1_440);
    assert_eq!(losses.finish(115_000_000), Some(vec![gap(80_000_000, 35_000_000)]));
}

#[test]
fn the_gap_limit_never_turns_a_healthy_interval_into_a_loss() {
    let mut losses = ScreenAudioLosses::new(1_000);
    let limit = ScreenAudioLosses::LIMIT as u64;
    for index in 0..limit {
        losses.dropped(index * 2..index * 2 + 1);
    }
    assert!(!losses.truncated());
    losses.dropped(3_000..3_001);
    assert!(losses.truncated());
    let mut clipped = losses.clone();
    clipped.finish(3_000_000_000);
    assert!(!clipped.truncated());
    let expected: Vec<_> = (0..limit).map(|index| gap(index * 2_000_000, 1_000_000)).collect();
    assert_eq!(losses.finish(4_000_000_000), Some(expected));
}

#[test]
fn the_asc_is_wrapped_into_an_es_descriptor_that_ends_with_it() {
    let asc = [0xF8, 0xE6, 0x50, 0x00];
    let esds = ScreenAudioMagicCookie::esds(&asc);
    assert_eq!(esds.first(), Some(&0x03));
    assert_eq!(usize::from(esds[1]), esds.len() - 2);
    let tagged = [&[0x05, 0x04][..], &asc].concat();
    assert!(esds.windows(tagged.len()).any(|window| window == tagged));
    assert!(esds.ends_with(&[0x06, 0x01, 0x02]));
}

#[test]
fn the_final_stereo_packet_converts_every_frame_without_waiting_for_more_input() {
    // Only the last 704 frames contain sound. Keep both channels distinct.
    let mut samples = vec![0_i16; 4_800 * 2];
    for frame in 4_096..4_800 {
        samples[frame * 2] = i16::MIN;
        samples[frame * 2 + 1] = 16_384;
    }
    let block = ScreenAudioPcmBlock {
        samples: Bytes::from(samples.iter().flat_map(|sample| sample.to_ne_bytes()).collect::<Vec<u8>>()),
        format: ScreenAudioSampleFormat::Int16,
        sample_rate: RATE,
        channels: 2,
        host_nanoseconds: ZERO,
    };
    let converted = direct_stereo_samples(&block).expect("stereo at the output rate converts directly");
    assert_eq!(converted.len(), samples.len());
    assert!(converted[..4_096 * 2].iter().all(|&sample| sample == 0.0));
    assert!(converted[4_096 * 2..].chunks_exact(2).all(|frame| frame == [-1.0, 0.5]));
}
