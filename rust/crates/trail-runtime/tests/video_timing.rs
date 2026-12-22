//! Still stretches, activity spans, sound metering and the clocks of an edit.

use trail_runtime::*;

const SECOND: u64 = 1_000_000_000;
const MS: u64 = 1_000_000;
const RATE: u32 = 1_000;

fn activity(spans: &[(u64, u64)]) -> VideoActivity {
    VideoActivity::from_spans(spans.iter().map(|&(a, b)| a..b))
}

fn find(duration: u64, picture: &[(u64, u64)], sound: &[(u64, u64)]) -> Vec<(u64, u64)> {
    StillStretches::find(duration, &activity(picture), &activity(sound))
        .into_iter()
        .map(|r| (r.start, r.end))
        .collect()
}

fn spans(activity: &VideoActivity) -> Vec<(u64, u64)> {
    activity.spans().iter().map(|r| (r.start, r.end)).collect()
}

#[test]
fn still_stretches_need_two_quiet_seconds() {
    let at = |t| (t, t);
    assert_eq!(
        find(4 * SECOND, &[at(0), at(3 * SECOND)], &[]),
        [(0, 3 * SECOND)]
    );
    assert_eq!(find(3 * SECOND, &[at(0), at(1_999 * MS)], &[]), []);
    assert_eq!(
        find(
            10 * SECOND,
            &[at(0), at(10 * SECOND)],
            &[(4 * SECOND, 5 * SECOND)]
        ),
        [(0, 4 * SECOND), (5 * SECOND, 10 * SECOND)]
    );
    assert_eq!(
        find(5 * SECOND, &[(0, SECOND)], &[]),
        [(SECOND, 5 * SECOND)]
    );
    assert_eq!(
        find(5 * SECOND, &[at(0), at(9 * SECOND)], &[]),
        [(0, 5 * SECOND)]
    );
}

#[test]
fn time_nobody_saw_splits_a_stretch() {
    let left = StillStretches::excluding(
        &[3 * SECOND..6 * SECOND],
        &[0..10 * SECOND, 20 * SECOND..22 * SECOND],
    );
    assert_eq!(
        left,
        [
            0..3 * SECOND,
            6 * SECOND..10 * SECOND,
            20 * SECOND..22 * SECOND
        ]
    );
    let nothing = StillStretches::excluding(&[SECOND..9 * SECOND], &[0..10 * SECOND]);
    assert!(nothing.is_empty());
}

#[test]
fn an_edit_keeps_half_a_second_at_each_end() {
    let editable = StillStretches::editable(&[SECOND..4 * SECOND, 10 * SECOND..11 * SECOND]);
    assert_eq!(editable, [1_500 * MS..3_500 * MS]);
}

#[test]
fn skip_removes_the_editable_part_and_keep_plays_the_whole_video() {
    for (handling, expected) in [
        (StillStretchHandling::Keep, 10 * SECOND),
        (StillStretchHandling::Skip, 7 * SECOND),
    ] {
        let map = VideoTimeMap::for_still_stretches(
            10 * SECOND,
            &[2 * SECOND..6 * SECOND],
            handling,
        );
        assert_eq!(map.output_duration(), expected);
    }
}

#[test]
fn marks_closer_than_two_seconds_join_into_one_span() {
    let mut activity = VideoActivity::new();
    for instant in [0, SECOND, 2_999 * MS, 5 * SECOND] {
        activity.mark_at(instant);
    }
    assert_eq!(
        spans(&activity),
        [(0, 2_999 * MS), (5 * SECOND, 5 * SECOND)]
    );
}

#[test]
fn a_late_mark_lands_in_place_and_joins_its_neighbours() {
    let mut activity = VideoActivity::new();
    for instant in [0, 10 * SECOND, 20 * SECOND] {
        activity.mark_at(instant);
    }
    activity.mark(8_500 * MS..9 * SECOND);
    activity.mark_at(4 * SECOND);
    assert_eq!(
        spans(&activity),
        [
            (0, 0),
            (4 * SECOND, 4 * SECOND),
            (8_500 * MS, 10 * SECOND),
            (20 * SECOND, 20 * SECOND),
        ]
    );
}

#[test]
fn a_long_range_swallows_the_spans_it_covers() {
    let mut swallowed = activity(&[(0, 0), (4 * SECOND, 4 * SECOND), (8 * SECOND, 8 * SECOND)]);
    swallowed.mark(3 * SECOND..9 * SECOND);
    assert_eq!(spans(&swallowed), [(0, 0), (3 * SECOND, 9 * SECOND)]);
}

fn measure(samples: &[f32], channels: usize) -> Vec<(u64, u64)> {
    let mut meter = SoundActivityMeter::new();
    meter.measure(samples, channels, RATE, 0);
    spans(&meter.finish())
}

#[test]
fn sound_is_marked_with_a_tenth_of_a_second_on_each_side() {
    assert_eq!(measure(&[0.003; 3_000], 1), []);
    let mut samples = vec![0.0; 3_000];
    samples[1_005] = 0.5;
    assert_eq!(measure(&samples, 1), [(900 * MS, 1_120 * MS)]);
    let mut stereo = vec![0.0; 200];
    stereo[41] = -0.2;
    assert_eq!(measure(&stereo, 2), [(0, 140 * MS)]);
    let mut not_a_number = vec![0.0; 100];
    not_a_number[50] = f32::NAN;
    assert_eq!(measure(&not_a_number, 1), [(0, 160 * MS)]);
}

#[test]
fn windows_follow_the_videos_clock_across_blocks() {
    let mut meter = SoundActivityMeter::new();
    meter.measure(&[0.0; 10], 1, RATE, 0);
    meter.measure(&[0.1; 10], 1, RATE, 10 * MS);
    assert_eq!(spans(&meter.finish()), [(0, 120 * MS)]);
}

#[test]
fn time_whose_sound_is_unknown_counts_as_sound() {
    let mut meter = SoundActivityMeter::new();
    meter.mark_unknown(5 * SECOND..6 * SECOND);
    assert_eq!(spans(&meter.finish()), [(4_900 * MS, 6_100 * MS)]);
}

#[test]
fn stillness_counts_lost_sound_as_sound_and_trusts_nothing_after_a_cut_loss_list() {
    let stillness = ScreenVideoStillness::new();
    stillness.picture_changed(0);
    let mut track = ScreenAudioTrack {
        file: "audio.m4a".to_owned(),
        start_nanoseconds: 0,
        codec: ScreenAudioCodec::Aac,
        sample_rate: 48_000,
        channels: 2,
        byte_count: 0,
        duration_nanoseconds: 10 * SECOND,
        gaps: Some(vec![ScreenAudioGap {
            start_nanoseconds: 4 * SECOND,
            duration_nanoseconds: SECOND,
        }]),
        gaps_truncated: None,
    };
    let found = stillness.stretches(10 * SECOND, &ScreenVideoSound::Recorded(track.clone()));
    let ranges: Vec<_> = found.iter().map(ScreenVideoStretch::range).collect();
    assert_eq!(ranges, [0..3_900 * MS, 5_100 * MS..10 * SECOND]);
    track.gaps_truncated = Some(true);
    assert!(
        stillness
            .stretches(10 * SECOND, &ScreenVideoSound::Recorded(track))
            .is_empty()
    );
}
