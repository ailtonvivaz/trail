use trail_android_tools::{AndroidCameraBackground, AndroidCameraCanvas, AndroidCameraVideoPreparing};
use trail_base::TrailErrorCode;
use trail_tools::CameraSourceFit;

use crate::AndroidCameraVideoComposer;
use crate::native::{asset, test_support};

#[tokio::test]
async fn composing_writes_a_canvas_sized_h264_video_with_the_fit_baked_in() {
    for fit in [CameraSourceFit::Contain, CameraSourceFit::Cover] {
        let folder = tempfile::tempdir().unwrap();
        let source = folder.path().join("wide.mov");
        let times: Vec<f64> = (0..10).map(|frame| f64::from(frame) / 30.0).collect();
        test_support::write_movie(&source, (320, 180), [0, 0, 255, 255], &times, None);
        let output = folder.path().join("out.mp4");
        let composer = AndroidCameraVideoComposer;
        // 128×96 is a whole number of H.264 macroblocks with a 72×96 safe area, the same 3:4
        // shape as the Emulator's.
        let canvas = AndroidCameraCanvas { width: 128, height: 96, background: AndroidCameraBackground::White };

        composer.compose(&source, &output, canvas, fit).await.unwrap();

        assert_eq!(asset::video_size(&output), Some((128, 96)));
        assert!(!test_support::track_kinds(&output).contains(&"soun".to_owned()));
        assert_eq!(test_support::video_codec(&output), Some(u32::from_be_bytes(*b"avc1")));

        let poster = composer.poster_png(&output, canvas).await.unwrap();
        let pixels = image::load_from_memory(&poster).unwrap().into_rgb8();
        let pixel = |x, y| pixels.get_pixel(x, y).0;
        // Middle of the safe area: the red picture either way.
        let [red, green, _] = pixel(36, 48);
        assert!(red > 200 && green < 60);
        // Top of the safe area: white letterbox for contain, picture for cover.
        let [red, green, blue] = pixel(36, 10);
        if fit == CameraSourceFit::Contain {
            assert!(red > 200 && green > 200 && blue > 200);
        } else {
            assert!(red > 200 && green < 60);
        }
        // Outside the safe area stays background: nothing spills into what the app never shows.
        assert!(pixel(120, 48).iter().all(|channel| *channel > 200));
    }
}

#[tokio::test]
async fn a_file_that_is_not_a_video_is_an_invalid_argument() {
    let folder = tempfile::tempdir().unwrap();
    let source = folder.path().join("not-a-video.mp4");
    std::fs::write(&source, "plain text").unwrap();

    let error = AndroidCameraVideoComposer
        .compose(
            &source,
            &folder.path().join("out.mp4"),
            AndroidCameraCanvas::EMULATOR_DEFAULT,
            CameraSourceFit::Contain,
        )
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
}
