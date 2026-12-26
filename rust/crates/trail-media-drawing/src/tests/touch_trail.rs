use crate::native::{Bitmap, Color};
use crate::touch_trail_drawing::smoothed;
use crate::{CGPoint, TouchPathPoint, TouchSample, TouchTrail, VideoTimeline, VideoTimelineAction, VideoTimelinePoint};

fn at(x: f64, y: f64) -> CGPoint {
    CGPoint { x, y }
}

#[test]
fn barely_moving_is_a_tap() {
    let mut trail = TouchTrail::default();
    trail.began(at(0.5, 0.5), 0.0);
    trail.moved(at(0.503, 0.5), 0.05);
    trail.ended(at(0.502, 0.501), 0.1);
    assert!(trail.is_tap());
    assert_eq!(trail.lift_time(), Some(0.1));
}

#[test]
fn moving_is_a_swipe() {
    let mut trail = TouchTrail::default();
    trail.began(at(0.2, 0.2), 0.0);
    trail.moved(at(0.4, 0.3), 0.1);
    trail.ended(at(0.6, 0.4), 0.2);
    assert!(!trail.is_tap());
}

#[test]
fn drops_samples_older_than_the_trail() {
    let mut trail = TouchTrail::default();
    trail.began(at(0.0, 0.0), 0.0);
    for step in 1..=200 {
        trail.moved(at(f64::from(step) / 200.0, 0.0), f64::from(step) / 100.0);
    }
    let oldest = trail.samples().get(1).map_or(0.0, |sample| sample.time);
    assert!(trail.samples().len() < 60);
    assert!(2.0 - oldest <= TouchTrail::LIFETIME + 0.11);
}

#[test]
fn shows_until_the_tail_is_gone() {
    let mut trail = TouchTrail::default();
    assert!(!trail.is_visible(0.0));
    trail.began(at(0.0, 0.0), 0.0);
    trail.ended(at(0.5, 0.0), 1.0);
    assert!(trail.is_visible(1.0 + TouchTrail::TAIL_SECONDS - 0.01));
    assert!(!trail.is_visible(1.0 + TouchTrail::TAIL_SECONDS + 0.01));
}

#[test]
fn smoothing_keeps_the_ends() {
    let samples: Vec<TouchSample> = (0..=40)
        .map(|index| TouchSample {
            point: at(f64::from(index) * 5.0, if index % 2 == 0 { 2.0 } else { -2.0 }),
            time: f64::from(index) / 100.0,
        })
        .collect();
    let curve = smoothed(&samples, 3.0, 1.5);
    assert_eq!(curve.first().map(|s| s.point), samples.first().map(|s| s.point));
    assert_eq!(curve.last().map(|s| s.point), samples.last().map(|s| s.point));
    // The zigzag between the ends is averaged away.
    let middle = curve[curve.len() / 2].point;
    assert!(middle.y.abs() < 1.0);
}

fn alpha(trail: &TouchTrail, time: f64, x: usize, y: usize) -> u8 {
    let size = 100;
    let bitmap = Bitmap::rgba(size, size).expect("bitmap");
    bitmap.translate(0.0, size as f64);
    bitmap.scale(1.0, -1.0);
    trail.draw(&bitmap, time, &Color::srgb(0.0, 0.48, 1.0, 1.0), false, true, |point| {
        at(point.x * size as f64, point.y * size as f64)
    });
    bitmap.pixel(x, y).expect("pixel")[3]
}

#[test]
fn draws_under_the_finger_and_nowhere_else() {
    let mut trail = TouchTrail::default();
    trail.began(at(0.2, 0.5), 0.0);
    trail.moved(at(0.5, 0.5), 0.1);
    assert!(alpha(&trail, 0.1, 50, 50) > 0);
    assert_eq!(alpha(&trail, 0.1, 50, 5), 0);
}

fn timeline_of(name: &str, driver: &str, points: &[(f64, f64, u64)], duration: u64) -> VideoTimeline {
    VideoTimeline {
        actions: vec![VideoTimelineAction {
            t: 1_000_000_000,
            name: name.to_owned(),
            driver: driver.to_owned(),
            points: points.iter().map(|&(x, y, ms)| VideoTimelinePoint { x, y, ms }).collect(),
            duration_milliseconds: duration,
        }],
        ..VideoTimeline::default()
    }
}

#[test]
fn timeline_rebuilds_the_trail_as_drawn_live() {
    let timeline = timeline_of("touch", "desktop", &[(0.1, 0.5, 0), (0.3, 0.5, 100), (0.5, 0.5, 200)], 200);

    assert!(timeline.touch_trails(900_000_000).is_empty());
    let during = timeline.touch_trails(1_150_000_000);
    assert_eq!(during.len(), 1);
    assert_eq!(during[0].trail.lift_time(), None);
    let head = during[0].trail.samples().last().map_or(0.0, |sample| sample.point.x);
    assert!((head - 0.4).abs() < 1e-9);

    let lifted = timeline.touch_trails(1_300_000_000);
    assert_eq!(lifted[0].trail.lift_time(), Some(0.2));
    assert!(!lifted[0].trail.is_tap());
    let gone = 1_200_000_000 + ((TouchTrail::TAIL_SECONDS + 0.01) * 1e9) as u64;
    assert!(timeline.touch_trails(gone).is_empty());
}

/// A double tap is drawn as two taps, the second after the mirror's gap.
#[test]
fn timeline_draws_a_double_tap_twice() {
    let timeline = timeline_of("doubleTap", "agent", &[(0.5, 0.25, 0)], 0);
    let gap = (TouchTrail::DOUBLE_TAP_GAP_SECONDS * 1e9) as u64;
    let times = |t: u64| timeline.touch_trails(t).iter().map(|moment| moment.time).collect::<Vec<_>>();

    assert_eq!(times(1_000_000_000 + gap / 2), [(gap / 2) as f64 / 1e9]);
    assert_eq!(times(1_000_000_000 + gap + 10_000_000), [(gap + 10_000_000) as f64 / 1e9, 0.01]);
}

#[test]
fn replaying_a_swipe_follows_its_duration_then_lifts() {
    let path =
        [TouchPathPoint { point: at(0.2, 0.8), seconds: 0.0 }, TouchPathPoint { point: at(0.2, 0.2), seconds: 0.4 }];
    let midway = TouchTrail::replaying(&path, 0.4, 0.2);
    assert_eq!(midway.lift_time(), None);
    let y = midway.samples().last().map_or(0.0, |sample| sample.point.y);
    assert!((y - 0.5).abs() < 1e-9);

    let lifted = TouchTrail::replaying(&path, 0.4, 0.5);
    assert_eq!(lifted.lift_time(), Some(0.4));
    assert!(!lifted.is_tap());
    assert_eq!(lifted.samples().last().map(|sample| sample.point), Some(at(0.2, 0.2)));
}

#[test]
fn replaying_a_tap_ripples_where_it_landed() {
    let path = [TouchPathPoint { point: at(0.5, 0.5), seconds: 0.0 }];
    let trail = TouchTrail::replaying(&path, 0.0, 0.1);
    assert!(trail.is_tap());
    assert_eq!(trail.lift_time(), Some(0.0));
    assert!(trail.is_visible(0.1));
    assert!(!trail.is_visible(TouchTrail::TAIL_SECONDS + 0.01));
    assert!(TouchTrail::replaying(&[], 0.0, 0.0).is_empty());
}

/// The ring keeps a finger's size: a phone as before, a foldable's square inner panel like its
/// cover.
#[test]
fn ring_keeps_finger_size() {
    // A 1206×2622 px phone at 3x.
    let phone = TouchTrail::unit(1_206.0, 2_622.0);
    assert!((phone / (1_206.0 / 320.0) - 1.0).abs() < 0.05);
    // A foldable at 2.625 px per dp: cover 1080×2424, inner 2076×2152.
    let cover = TouchTrail::unit(1_080.0, 2_424.0) / 2.625;
    let inner = TouchTrail::unit(2_076.0, 2_152.0) / 2.625;
    assert!((inner / cover - 1.0).abs() < 0.15);
    assert_eq!(TouchTrail::unit(2_152.0, 2_076.0), TouchTrail::unit(2_076.0, 2_152.0));
}
