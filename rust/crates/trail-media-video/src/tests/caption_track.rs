use trail_media_drawing::VideoCaption;

use super::write_wav;
use crate::native::test_support;

#[test]
fn a_video_whose_captions_span_seconds_finishes_with_its_subtitle_track() {
    let folder = tempfile::tempdir().unwrap();
    let file = folder.path().join("captions.mp4");
    // One long phrase, a gap, and a phrase that lasts to the end: samples of several seconds each.
    let captions = [
        VideoCaption::new("Para ir à tela de Início: deslize um dedo para cima", 0.1, 3.6),
        VideoCaption::new("OK, Botão", 4.2, 8.0),
    ];

    test_support::write_captioned_movie(&file, 8, &captions, None);

    assert_eq!(test_support::track_kinds(&file), ["sbtl", "vide"]);
}

#[test]
fn a_video_with_sound_and_captions_finishes_as_the_sound_drains_alongside_the_subtitles() {
    let folder = tempfile::tempdir().unwrap();
    let sound = folder.path().join("silence.wav");
    write_wav(&sound, 44_100, 1, &vec![0; 44_100 * 8]);
    let file = folder.path().join("captions.mp4");
    let captions = [VideoCaption::new("Ajustes, Título", 0.5, 4.0), VideoCaption::new("Geral, Botão", 4.0, 5.0)];

    test_support::write_captioned_movie(&file, 8, &captions, Some(&sound));

    assert_eq!(test_support::track_kinds(&file), ["sbtl", "soun", "vide"]);
}

#[test]
fn draining_after_the_writer_was_cancelled_ends_with_an_error_instead_of_waiting() {
    let folder = tempfile::tempdir().unwrap();

    let (drained, finished) = test_support::drain_after_cancel(&folder.path().join("cancelled.mp4"));

    assert!(drained.is_err());
    assert!(finished);
}
