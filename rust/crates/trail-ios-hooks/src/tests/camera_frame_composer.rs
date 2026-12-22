use super::*;

const RED: [u8; 4] = [255, 0, 0, 255];
const GREEN: [u8; 4] = [0, 255, 0, 255];
const BLUE: [u8; 4] = [0, 0, 255, 255];

fn image(width: usize, height: usize, pixels: &[[u8; 4]]) -> CameraImage {
    CameraImage::from_rgba(&pixels.concat(), width, height).unwrap()
}

fn geometry(width: i64, height: i64, safe_area: [i64; 4]) -> CameraPixelGeometry {
    let [x, y, safe_width, safe_height] = safe_area;
    CameraPixelGeometry::new(width, height, Some(CameraPixelRect::new(x, y, safe_width, safe_height))).unwrap()
}

fn compose(
    source: &CameraImage,
    geometry: CameraPixelGeometry,
    fit: CameraFrameFit,
    mirror: bool,
) -> ComposedCameraFrame {
    CameraFrameComposer::compose(source, geometry, fit, mirror).unwrap()
}

/// BGRA of the published pixel.
fn pixel(frame: &ComposedCameraFrame, x: usize, y: usize) -> [u8; 4] {
    let offset = (y * frame.width as usize + x) * 4;
    frame.bgra[offset..offset + 4].try_into().unwrap()
}

const PUBLISHED_RED: [u8; 4] = [0, 0, 255, 255];
const PUBLISHED_GREEN: [u8; 4] = [0, 255, 0, 255];
const PUBLISHED_BLUE: [u8; 4] = [255, 0, 0, 255];
const BLACK: [u8; 4] = [0, 0, 0, 255];

#[test]
fn canonical_sensor_is_four_by_three_with_a_centered_safe_area() {
    let portrait = CameraPixelGeometry::camera_sensor(390, 844, 1_440).unwrap();
    assert_eq!((portrait.width, portrait.height), (1_080, 1_440));
    assert!(portrait.safe_area.width < portrait.width);
    assert_eq!(portrait.safe_area.height, portrait.height);
    assert_eq!(portrait.safe_area.x, (portrait.width - portrait.safe_area.width) / 2);

    let landscape = CameraPixelGeometry::camera_sensor(844, 390, 1_440).unwrap();
    assert_eq!((landscape.width, landscape.height), (1_440, 1_080));
}

#[test]
fn contain_touches_the_edges_while_cover_fills_the_sensor() {
    let source = image(4, 2, &[RED; 8]);
    let geometry = geometry(8, 8, [2, 1, 4, 6]);

    let contain = compose(&source, geometry, CameraFrameFit::Contain, false);
    assert_eq!(contain.content, CameraPixelRect::new(0, 2, 8, 4));
    assert_eq!(pixel(&contain, 0, 0), BLACK);
    assert_eq!(pixel(&contain, 0, 2), PUBLISHED_RED);
    assert_eq!(pixel(&contain, 7, 5), PUBLISHED_RED);

    let cover = compose(&source, geometry, CameraFrameFit::Cover, false);
    assert_eq!(cover.content, CameraPixelRect::new(-4, 0, 16, 8));
    assert_eq!(pixel(&cover, 0, 0), PUBLISHED_RED);
    assert_eq!(pixel(&cover, 7, 7), PUBLISHED_RED);
}

#[test]
fn row_zero_of_the_published_buffer_is_the_top_of_the_picture() {
    let source = image(2, 2, &[RED, RED, BLUE, BLUE]);
    let frame = compose(&source, geometry(4, 4, [0, 0, 4, 4]), CameraFrameFit::Contain, false);
    assert_eq!(pixel(&frame, 0, 0), PUBLISHED_RED);
    assert_eq!(pixel(&frame, 3, 0), PUBLISHED_RED);
    assert_eq!(pixel(&frame, 0, 3), PUBLISHED_BLUE);
    assert_eq!(pixel(&frame, 3, 3), PUBLISHED_BLUE);
}

#[test]
fn contain_content_rect_is_upright_inside_the_sensor() {
    let source = image(2, 2, &[GREEN, RED, RED, RED]);
    let frame = compose(&source, geometry(8, 16, [2, 0, 4, 16]), CameraFrameFit::Contain, false);
    assert_eq!(frame.content, CameraPixelRect::new(0, 4, 8, 8));
    assert_eq!(pixel(&frame, 0, 0), BLACK);
    assert_eq!(pixel(&frame, 0, 4), PUBLISHED_GREEN);
    assert_eq!(pixel(&frame, 7, 11), PUBLISHED_RED);
    assert_eq!(pixel(&frame, 0, 11), PUBLISHED_RED);
}

#[test]
fn mirror_swaps_left_and_right_inside_the_content_only() {
    let source = image(2, 1, &[RED, BLUE]);
    let geometry = geometry(8, 8, [2, 0, 4, 8]);

    let plain = compose(&source, geometry, CameraFrameFit::Contain, false);
    assert_eq!(plain.content, CameraPixelRect::new(0, 2, 8, 4));
    assert_eq!(pixel(&plain, 0, 2), PUBLISHED_RED);
    assert_eq!(pixel(&plain, 7, 2), PUBLISHED_BLUE);

    let mirrored = compose(&source, geometry, CameraFrameFit::Contain, true);
    assert_eq!(mirrored.content, plain.content);
    assert_eq!(pixel(&mirrored, 0, 2), PUBLISHED_BLUE);
    assert_eq!(pixel(&mirrored, 7, 2), PUBLISHED_RED);
    assert_eq!(pixel(&mirrored, 3, 0), BLACK);
    assert_eq!(pixel(&mirrored, 3, 7), BLACK);
}
