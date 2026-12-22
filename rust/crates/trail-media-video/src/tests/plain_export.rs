use std::path::Path;
use std::sync::Arc;

use trail_daemon_services::{DaemonCaptureExport, DaemonCaptureVideo, DaemonVideoCodec};
use trail_media_drawing::{CGSize, VideoCaption, VideoCaptionStrips};
use trail_runtime::{
    ScreenAudioCodec, ScreenAudioTrack, ScreenPixelSize, ScreenVideoCaption, ScreenVideoSegment, ScreenVideoSound,
};

use super::write_wav;
use crate::native::test_support;
use crate::plain_exporter;
use trail_daemon_services::PlainVideoExport;

/// A white 160 × 320 screen that changed at `times`, `seconds` long.
fn recorded(folder: &Path, times: &[f64], seconds: u64) -> DaemonCaptureVideo {
    test_support::write_movie(
        &folder.join("segment.mp4"),
        (160, 320),
        [255, 255, 255, 255],
        times,
        Some(seconds as f64),
    );
    std::fs::write(folder.join("timeline.jsonl"), b"").unwrap();
    let mut video = DaemonCaptureVideo::new("timeline.jsonl");
    video.duration_nanoseconds = Some(seconds * 1_000_000_000);
    video.segments = vec![ScreenVideoSegment {
        panel: "panel-0".to_owned(),
        file: "segment.mp4".to_owned(),
        pixel_size: ScreenPixelSize::new(160, 320).unwrap(),
        codec: "h264".to_owned(),
        start_nanoseconds: 0,
        frames: times.len() as u64,
        skipped_frames: 0,
        byte_count: 1,
    }];
    video
}

async fn export(
    folder: &Path,
    video: DaemonCaptureVideo,
    captions: Vec<ScreenVideoCaption>,
    name: &str,
) -> DaemonCaptureExport {
    plain_exporter::export(PlainVideoExport {
        capture_id: "01J0000000000000000000000A".to_owned(),
        video,
        directory: folder.to_path_buf(),
        codec: DaemonVideoCodec::H264,
        rotate_by_held_orientation: false,
        captions,
        time_map: None,
        file: folder.join(name),
        progress: Arc::new(|_| {}),
    })
    .await
    .unwrap()
}

fn caption(text: &str, start: u64, end: u64) -> ScreenVideoCaption {
    ScreenVideoCaption { text: text.to_owned(), start, end, whole_end: None }
}

#[tokio::test]
async fn a_caption_said_on_a_still_screen_appears_and_goes_at_its_own_times() {
    // The second case has times between milliseconds, as the recording's nanoseconds give.
    for (start, end) in [(1_000_000_000, 2_000_000_000), (1_234_400_000, 2_345_400_000)] {
        let folder = tempfile::tempdir().unwrap();
        // The screen changed only at the start and at 3 s, in a 4 s video.
        let video = recorded(folder.path(), &[0.0, 3.0], 4);

        export(folder.path(), video, vec![caption("OK, Botão", start, end)], "export.mp4").await;

        let (start, end) = (start as f64 / 1e9, end as f64 / 1e9);
        // Halfway up the strip, in its side padding: dark while said, white before and after.
        let strips = VideoCaptionStrips::new(
            &[VideoCaption::new("OK, Botão", start, end)],
            CGSize { width: 160.0, height: 320.0 },
        )
        .unwrap();
        let strip = strips.strip(start).unwrap();
        let x = strip.frame.origin.x as usize + 3;
        let y = 320 - (strip.frame.origin.y + strip.frame.size.height / 2.0) as usize;
        let pictures = test_support::greens(&folder.path().join("export.mp4"), x, y);
        for change in [start, end] {
            assert!(
                pictures.iter().any(|(time, _)| *time >= change && *time < change + 0.003),
                "{change} in {pictures:?}"
            );
        }
        for (time, green) in pictures {
            if time >= start && time < end {
                assert!(green < 110, "at {time}");
            } else {
                assert!(green > 200, "at {time}");
            }
        }
    }
}

#[tokio::test]
async fn a_video_with_recorded_sound_and_captions_finishes_its_export() {
    let folder = tempfile::tempdir().unwrap();
    let mut video = recorded(folder.path(), &[0.0, 11.0], 12);
    // Noise and not silence: silence compresses to almost nothing, so the writer never has to wait
    // for it. A fixed sequence, so every run writes the same sound.
    let mut state: u32 = 1;
    let noise: Vec<i16> = (0..48_000 * 12 * 2)
        .map(|_| {
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            ((state as f32 / u32::MAX as f32 - 0.5) * 32_767.0) as i16
        })
        .collect();
    let sound = folder.path().join("audio.wav");
    write_wav(&sound, 48_000, 2, &noise);
    video.sound = ScreenVideoSound::Recorded(ScreenAudioTrack {
        file: "audio.wav".to_owned(),
        start_nanoseconds: 0,
        codec: ScreenAudioCodec::Aac,
        sample_rate: 48_000,
        channels: 2,
        byte_count: std::fs::metadata(&sound).unwrap().len(),
        duration_nanoseconds: 12_000_000_000,
        gaps: None,
        gaps_truncated: None,
    });
    // Many captions: the subtitle track cannot be written all at once, so it must keep moving
    // while the sound drains.
    let captions = (0..12u64)
        .map(|index| caption(&format!("Item {index}"), index * 1_000_000_000, index * 1_000_000_000 + 500_000_000))
        .collect();

    export(folder.path(), video, captions, "export.mp4").await;

    assert_eq!(test_support::track_kinds(&folder.path().join("export.mp4")), ["sbtl", "soun", "vide"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn more_exports_at_once_than_the_mac_has_cores_all_finish() {
    let folder = tempfile::tempdir().unwrap();
    let video = recorded(folder.path(), &[0.0, 1.0, 2.0, 3.0], 4);
    let count = std::thread::available_parallelism().unwrap().get() * 2;

    let tasks: Vec<_> = (0..count)
        .map(|index| {
            let (directory, video) = (folder.path().to_path_buf(), video.clone());
            tokio::spawn(
                async move { export(&directory, video, Vec::new(), &format!("export-{index}.mp4")).await.frames },
            )
        })
        .collect();
    let mut frames = Vec::new();
    for task in tasks {
        frames.push(task.await.unwrap());
    }

    assert_eq!(frames, vec![Some(4); count]);
}
