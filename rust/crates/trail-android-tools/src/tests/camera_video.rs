use std::path::Path;

use trail_base::TrailErrorCode;
use trail_tools::CameraSourceFit;

use crate::{
    AndroidCameraAffine, AndroidCameraCanvas, AndroidCameraRect, AndroidCameraVideoPlacement,
    AndroidCameraVideoPreparing, AndroidCameraVideoUnavailable,
};

#[test]
fn contain_fits_a_wide_video_cover_fills_and_nothing_spills_outside_the_safe_area() {
    let canvas = AndroidCameraCanvas::EMULATOR_DEFAULT;
    let place = |fit| AndroidCameraVideoPlacement::new(1920.0, 1080.0, AndroidCameraAffine::IDENTITY, canvas, fit);

    let contain = place(CameraSourceFit::Contain);
    assert_eq!(contain.drawn_rect.width.round(), 360.0);
    assert_eq!(contain.drawn_rect.height.round(), 203.0);
    assert_eq!(contain.drawn_rect.mid_y().round(), 240.0);
    assert_eq!(contain.source_crop, AndroidCameraRect { x: 0.0, y: 0.0, width: 1920.0, height: 1080.0 });

    let cover = place(CameraSourceFit::Cover);
    assert_eq!(cover.drawn_rect.height.round(), 480.0);
    assert_eq!(cover.drawn_rect.mid_x().round(), 180.0);
    // Only the middle 3:4 slice of the 16:9 frame reaches the safe area.
    assert!((cover.source_crop.width - 1080.0 * 0.75).abs() <= 2.0);
    assert!((cover.source_crop.mid_x() - 960.0).abs() <= 1.0);
}

#[test]
fn a_rotated_track_is_placed_upright() {
    // A portrait recording: landscape pixels with a 90 degree preferred transform.
    let rotate = AndroidCameraAffine { a: 0.0, b: 1.0, c: -1.0, d: 0.0, tx: 1080.0, ty: 0.0 };
    let placement = AndroidCameraVideoPlacement::new(
        1920.0,
        1080.0,
        rotate,
        AndroidCameraCanvas::EMULATOR_DEFAULT,
        CameraSourceFit::Contain,
    );

    assert_eq!(placement.drawn_rect.width.round(), 270.0);
    assert_eq!(placement.drawn_rect.height.round(), 480.0);
    assert!(placement.drawn_rect.x >= 0.0);
}

#[tokio::test]
async fn without_a_composer_video_is_a_typed_unavailable_capability() {
    let error = AndroidCameraVideoUnavailable
        .compose(
            Path::new("clip.mp4"),
            Path::new("out.mp4"),
            AndroidCameraCanvas::EMULATOR_DEFAULT,
            CameraSourceFit::Contain,
        )
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("reason"), Some("video_composer_unavailable"));
}
