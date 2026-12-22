use crate::native::fixtures::{alpha_png, solid_png, write_pdf};
use crate::native::{PREMULTIPLIED_LAST, Picture};
use crate::{
    CoreGraphicsIosDeviceFrameRenderer, IosDeviceFrameNineSliceComposition, IosDeviceFrameNineSlicePiece,
    IosDeviceFrameRaster, IosDeviceFrameRendering, IosDeviceFrameRotation, is_unused_placeholder_artwork,
    volume_jobs_swapped,
};

use super::support::{rect, size};

const RENDERER: CoreGraphicsIosDeviceFrameRenderer = CoreGraphicsIosDeviceFrameRenderer;

fn raster(alphas: &[Vec<u8>]) -> IosDeviceFrameRaster {
    IosDeviceFrameRaster { png: alpha_png(alphas), pixel_size: size(alphas[0].len() as i64, alphas.len() as i64) }
}

fn alphas(raster: &IosDeviceFrameRaster) -> Vec<Vec<u8>> {
    let picture = Picture::decode(&raster.png).expect("an image");
    let (width, height) = (picture.width(), picture.height());
    let pixels = picture.pixels(width, height, PREMULTIPLIED_LAST).expect("pixels");
    pixels.chunks(width * 4).map(|row| row.chunks(4).map(|pixel| pixel[3]).collect()).collect()
}

#[test]
fn rasterizes_pdf_artwork_at_scale_two() {
    let root = tempfile::tempdir().expect("a root");
    let pdf = root.path().join("chrome.pdf");
    write_pdf(&pdf, 11.0, 13.0, [0.0, 0.0, 11.0, 13.0], [0.2, 0.4, 0.8]);

    let raster = RENDERER.render_pdf(&pdf, 2.0).expect("a raster");

    assert_eq!(raster.pixel_size, size(22, 26));
    assert!(raster.png.starts_with(&[0x89, 0x50, 0x4E, 0x47]));
    assert!(Picture::decode(&raster.png).is_some());
}

#[test]
fn a_well_is_opaque_only_where_the_case_is_fully_transparent_top_row_first() {
    // 3 x 2 case: the top-left pixel is clear, the bottom-left is the translucent case edge, the
    // rest is solid.
    let case = raster(&[vec![0, 255, 255], vec![51, 255, 255]]);

    let well = RENDERER.transparent_well(&case, &rect(0.0, 0.0, 2.0, 2.0)).expect("read").expect("a well");

    assert_eq!(well.pixel_size, size(2, 2));
    assert_eq!(alphas(&well), [[255, 0], [0, 0]]);
}

#[test]
fn turning_artwork_carries_its_top_left_corner_where_the_rects_go_never_mirrored() {
    let cases = [
        (IosDeviceFrameRotation::Clockwise, vec![vec![255, 0], vec![255, 255], vec![255, 255]]),
        (IosDeviceFrameRotation::Counterclockwise, vec![vec![255, 255], vec![255, 255], vec![0, 255]]),
        (IosDeviceFrameRotation::UpsideDown, vec![vec![255, 255, 255], vec![255, 255, 0]]),
    ];
    // 3 x 2 artwork, clear only at its top-left.
    let artwork = raster(&[vec![0, 255, 255], vec![255, 255, 255]]);
    for (rotation, expected) in cases {
        let turned = RENDERER.rotate(&artwork, rotation).expect("turned");
        assert_eq!(alphas(&turned), expected, "{rotation:?}");
    }
}

#[test]
fn a_pdf_page_rasterizes_upright() {
    let root = tempfile::tempdir().expect("a root");
    let pdf = root.path().join("corner.pdf");
    // 3 x 2 pt page, PDF space (y up): only the top-left point is painted.
    write_pdf(&pdf, 3.0, 2.0, [0.0, 1.0, 1.0, 1.0], [0.0, 0.0, 0.0]);

    let raster = RENDERER.render_pdf(&pdf, 1.0).expect("a raster");

    assert_eq!(alphas(&raster), [[255, 0, 0], [0, 0, 0]]);
}

#[test]
fn composition_sets_each_upright_piece_at_its_top_left_rect_unmirrored() {
    let piece = raster(&[vec![255, 0], vec![0, 0]]);

    let composed = RENDERER
        .compose_nine_slice(&IosDeviceFrameNineSliceComposition {
            frame_size: size(3, 3),
            pieces: vec![IosDeviceFrameNineSlicePiece { raster: piece, destination_rect: rect(1.0, 0.0, 2.0, 2.0) }],
        })
        .expect("composed");
    let held_back = RENDERER.compose_held_back(size(3, 3), &[], &composed, &[]).expect("held back");

    let expected = [[0, 255, 0], [0, 0, 0], [0, 0, 0]];
    assert_eq!(alphas(&composed), expected);
    assert_eq!(alphas(&held_back), expected);
}

#[test]
fn ipados_gives_the_volume_jobs_by_place() {
    // iPad Pro 13-inch (M5): volume-up at 100 pt, volume-down at 163 pt down the right edge.
    let cases = [
        (IosDeviceFrameRotation::None, false),
        (IosDeviceFrameRotation::Clockwise, false),
        (IosDeviceFrameRotation::Counterclockwise, true),
        (IosDeviceFrameRotation::UpsideDown, true),
    ];
    for (rotation, swapped) in cases {
        assert_eq!(volume_jobs_swapped(true, 100.0, 163.0, rotation), swapped, "{rotation:?}");
    }
}

#[test]
fn on_a_top_edge_the_right_button_raises() {
    assert!(!volume_jobs_swapped(false, 158.0, 82.0, IosDeviceFrameRotation::None));
    assert!(volume_jobs_swapped(false, 82.0, 158.0, IosDeviceFrameRotation::None));
}

#[test]
fn the_solid_red_unused_slab_is_a_placeholder_a_dark_bezel_is_not() {
    let solid = |red, green, blue| IosDeviceFrameRaster { png: solid_png(8, red, green, blue), pixel_size: size(8, 8) };

    assert!(is_unused_placeholder_artwork(&solid(255, 38, 0)));
    assert!(!is_unused_placeholder_artwork(&solid(28, 28, 30)));
}

#[test]
fn a_piece_that_cannot_be_decoded_is_treated_as_real_artwork() {
    let raster = IosDeviceFrameRaster { png: b"not a png".to_vec(), pixel_size: size(4, 4) };

    assert!(!is_unused_placeholder_artwork(&raster));
}
