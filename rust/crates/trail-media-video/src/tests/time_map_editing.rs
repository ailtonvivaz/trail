use trail_media_drawing::VideoCaption;
use trail_runtime::{StillStretchHandling, VideoTimeMap};

#[cfg(target_os = "macos")]
use crate::native::test_support;
use crate::{captions, output_nanoseconds, source_nanoseconds};

const SECOND: u64 = 1_000_000_000;

/// Still from 2 s to 6 s of a 10 s video: 2.5 s to 5.5 s is edited.
fn skip() -> VideoTimeMap {
    let still = 2 * SECOND..6 * SECOND;
    VideoTimeMap::for_still_stretches(10 * SECOND, std::slice::from_ref(&still), StillStretchHandling::Skip)
}

#[test]
fn a_removed_instant_lands_at_the_join_and_others_move_back_by_what_was_removed() {
    let map = skip();
    assert_eq!(output_nanoseconds(&map, SECOND), SECOND);
    assert_eq!(output_nanoseconds(&map, 4 * SECOND), 2_500_000_000);
    assert_eq!(output_nanoseconds(&map, 8 * SECOND), 5 * SECOND);
}

#[test]
fn an_output_picture_shows_the_source_instant_after_the_join() {
    let map = skip();
    assert_eq!(source_nanoseconds(&map, 3 * SECOND), 6 * SECOND);
    assert_eq!(source_nanoseconds(&map, SECOND), SECOND);
}

#[test]
fn captions_move_with_the_edit_and_one_inside_a_removed_stretch_is_dropped() {
    let caption = |text: &str, start, end, whole_end| VideoCaption { text: text.to_owned(), start, end, whole_end };

    let mapped = captions(
        &skip(),
        &[caption("before", 1.0, 2.0, None), caption("inside", 3.0, 4.0, None), caption("after", 7.0, 8.0, Some(9.0))],
    );

    assert_eq!(mapped, [caption("before", 1.0, 2.0, None), caption("after", 4.0, 5.0, Some(6.0))]);
}

#[cfg(target_os = "macos")]
#[test]
fn removing_a_stretch_from_a_composition_shortens_every_track_by_it() {
    let folder = tempfile::tempdir().unwrap();
    let movie = folder.path().join("movie.mov");
    let times: Vec<f64> = (0..10).map(f64::from).collect();
    test_support::write_movie(&movie, (64, 64), [128, 128, 128, 255], &times, Some(10.0));

    assert_eq!(test_support::edited_duration(&movie, 10, &skip()), 7.0);
}
