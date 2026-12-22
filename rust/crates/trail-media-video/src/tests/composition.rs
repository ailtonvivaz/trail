use trail_daemon_services::{CaptureVideoSegment, CaptureVideoSource};

use crate::native::test_support;

#[test]
fn the_last_picture_is_held_over_a_stretch_nobody_recorded() {
    let folder = tempfile::tempdir().unwrap();
    let gray = [128, 128, 128, 255];
    // Each segment runs on the video's clock and opens on a picture before its first real one.
    test_support::write_movie(&folder.path().join("0001.mp4"), (160, 96), gray, &[0.0, 0.002, 0.5, 1.0], None);
    test_support::write_movie(&folder.path().join("0002.mp4"), (160, 96), gray, &[0.0, 4.002, 4.5], Some(5.0));
    let segment = |file: &str, start_milliseconds| CaptureVideoSegment {
        file: file.to_owned(),
        panel: "panel-0".to_owned(),
        start_milliseconds,
        width: 160,
        height: 96,
    };
    let video = CaptureVideoSource {
        folder: folder.path().to_path_buf(),
        segments: vec![segment("0001.mp4", 0), segment("0002.mp4", 4_000)],
        timeline_file: "timeline.jsonl".to_owned(),
        duration_milliseconds: Some(5_000),
        fold_hardware_model: None,
        audio: None,
        captions: Vec::new(),
        time_map: None,
    };

    let (empty, duration) = test_support::movie_gaps(&video);

    assert_eq!(empty, 0);
    assert!((duration - 5.0).abs() < 0.1, "{duration}");
}
