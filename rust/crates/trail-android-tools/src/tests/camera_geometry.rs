use trail_base::TrailErrorCode;
use trail_tools::{CameraFrameRect, CameraSourceFit};

use super::camera_support::{CANVAS, solid};
use crate::{
    AndroidCameraBackground::Black, AndroidCameraCanvas, AndroidCameraComposeLayout, AndroidCameraPng,
    AndroidCameraThumbnailLayout,
};

#[test]
fn the_safe_area_keeps_only_56_25_percent_of_the_width() {
    let canvas = AndroidCameraCanvas::EMULATOR_DEFAULT;

    assert_eq!((canvas.width, canvas.height), (640, 480));
    assert_eq!(canvas.safe_area(), CameraFrameRect { x: 0, y: 0, width: 360, height: 480 });
}

#[test]
fn where_a_source_lands_in_the_canvas() {
    use CameraSourceFit::{Contain, Cover};
    let layout = |scale, draw_width, draw_height, offset_y, sample_x| AndroidCameraComposeLayout {
        scale,
        draw_width,
        draw_height,
        offset_x: 0,
        offset_y,
        sample_x,
        sample_y: 0.0,
    };
    let default = AndroidCameraCanvas::EMULATOR_DEFAULT;
    // Scales are powers of two or whole numbers, so every expected value is exact.
    let examples = [
        ((360, 90), default, Contain, layout(1.0, 360, 90, 195, 0.0)),
        ((36, 12), CANVAS, Contain, layout(1.0, 36, 12, 18, 0.0)),
        ((36, 12), CANVAS, Cover, layout(4.0, 36, 48, 0, 13.5)),
        ((36, 36), CANVAS, Contain, layout(1.0, 36, 36, 6, 0.0)),
        ((72, 96), CANVAS, Contain, layout(0.5, 36, 48, 0, 0.0)),
        ((1, 1), CANVAS, Contain, layout(36.0, 36, 36, 6, 0.0)),
        ((1, 1), CANVAS, Cover, layout(48.0, 36, 48, 0, 0.125)),
    ];
    for ((width, height), canvas, fit, expected) in examples {
        assert_eq!(AndroidCameraComposeLayout::new(width, height, canvas, fit), expected, "{width}x{height} {fit:?}");
    }
}

#[test]
fn thumbnail_size() {
    let layout = |step, width, height| Some(AndroidCameraThumbnailLayout { step, width, height });
    let examples = [
        ((640, 480), 1, layout(640, 1, 1)),
        ((640, 480), 320, layout(2, 320, 240)),
        ((640, 480), 300, layout(3, 214, 160)),
        ((640, 480), 639, layout(2, 320, 240)),
        ((100, 3), 1, layout(100, 1, 1)),
        ((640, 480), 640, None),
        ((640, 480), 1000, None),
    ];
    for ((width, height), max_width, expected) in examples {
        assert_eq!(AndroidCameraThumbnailLayout::new(width, height, max_width), expected, "max {max_width}");
    }
}

#[test]
fn contain_keeps_the_content_inside_the_safe_area_and_leaves_the_cropped_region_white() {
    let composed = AndroidCameraPng::compose(&solid(36, 36, Black), CANVAS, CameraSourceFit::Contain).unwrap();

    assert_eq!(AndroidCameraPng::dimensions(&composed), Some((CANVAS.width, CANVAS.height)));
    assert_eq!(AndroidCameraPng::pixel(&composed, 18, 24).unwrap(), [0, 0, 0, 255]);
    assert_eq!(AndroidCameraPng::pixel(&composed, 50, 24).unwrap(), [255, 255, 255, 255]);
}

#[test]
fn contain_letterboxes_while_cover_fills_the_safe_area() {
    let input = solid(36, 12, Black);

    let contained = AndroidCameraPng::compose(&input, CANVAS, CameraSourceFit::Contain).unwrap();
    let covered = AndroidCameraPng::compose(&input, CANVAS, CameraSourceFit::Cover).unwrap();

    assert_eq!(AndroidCameraPng::pixel(&contained, 18, 5).unwrap()[0], 255);
    assert_eq!(AndroidCameraPng::pixel(&contained, 18, 24).unwrap()[0], 0);
    assert_eq!(AndroidCameraPng::pixel(&covered, 18, 5).unwrap()[0], 0);
    assert_eq!(AndroidCameraPng::pixel(&covered, 50, 24).unwrap()[0], 255);
}

#[test]
fn a_thumbnail_is_encoded_at_the_laid_out_size() {
    let source = solid(8, 6, Black);

    assert_eq!(AndroidCameraPng::dimensions(&AndroidCameraPng::thumbnail(&source, 1).unwrap()), Some((1, 1)));
    assert_eq!(AndroidCameraPng::thumbnail(&source, 8).unwrap(), source);
}

#[test]
fn full_validation_rejects_truncated_and_oversized_headers() {
    let source = solid(2, 2, Black);
    let truncated = source[..24].to_vec();
    let mut oversized = source;
    oversized[16..20].copy_from_slice(&[0x7F, 0xFF, 0xFF, 0xFF]);

    for data in [truncated, oversized] {
        assert_eq!(AndroidCameraPng::dimensions(&data), None);
        assert_eq!(AndroidCameraPng::validated_dimensions(&data).unwrap_err().code, TrailErrorCode::InvalidArgument);
    }
}

#[test]
fn full_validation_rejects_corrupt_pixel_data_behind_a_valid_header() {
    let mut source = solid(2, 2, Black);
    let payload = source.windows(4).position(|window| window == b"IDAT").unwrap() + 4;
    source[payload] ^= 0xFF;

    assert_eq!(AndroidCameraPng::dimensions(&source), Some((2, 2)));
    let error = AndroidCameraPng::validated_dimensions(&source).unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("png_decode_failed"));
}
