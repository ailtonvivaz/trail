//! The device's shell in its own portrait (the panel's native buffer layout), as pixels: what is
//! drawn under the screen, the screen's opening as a mask, and what is drawn over it. Rendered once
//! per export from the shell artwork, the way the mirror draws it.

use objc2_core_foundation::{CGPoint, CGRect, CGSize};
use trail_daemon_services::{CaptureShell, CaptureShellLayer, CaptureShellRole};
use trail_logging::LogValue;
use trail_runtime::ScreenRect;

use crate::LOG;
use crate::capture_image_renderer::rotated;
use crate::native::{Bitmap, Blend, Color, Path, Picture};

#[derive(Clone)]
pub struct DeviceShellArt {
    pub size: CGSize,
    /// The screen's opening, in the art's pixels, top-left origin.
    pub display_rect: CGRect,
    pub under: Picture,
    /// Gray, no alpha: white where the screen shows.
    pub mask: Picture,
    pub over: Picture,
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> CGRect {
    CGRect { origin: CGPoint { x, y }, size: CGSize { width, height } }
}

impl DeviceShellArt {
    /// `display_pixels`: the native buffer's size, so the screen keeps its own resolution.
    pub fn render(shell: &CaptureShell, display_pixels: CGSize) -> Option<Self> {
        let turns = shell.quarter_turns.rem_euclid(4);
        let frame = CGSize { width: shell.frame_width as f64, height: shell.frame_height as f64 };
        let (native_size, native_display) = native(frame, cg_rect(&shell.display_rect), turns);
        if !(native_display.size.width > 0.0 && frame.width > 0.0 && frame.height > 0.0) {
            return None;
        }
        let scale = display_pixels.width / native_display.size.width;
        let pixels = CGSize { width: (frame.width * scale).round(), height: (frame.height * scale).round() };
        let layers: Vec<(&CaptureShellLayer, Option<Picture>)> =
            shell.layers.iter().map(|layer| (layer, layer_image(layer))).collect();
        let draw = |role: CaptureShellRole, bitmap: &Bitmap| {
            for (layer, image) in layers.iter().filter(|(layer, _)| layer.role == role) {
                if let Some(image) = image {
                    bitmap.draw(image, flipped(cg_rect(&layer.destination_rect), scale, pixels.height));
                }
            }
        };
        let under = canvas(pixels, |bitmap| draw(CaptureShellRole::Underlay, bitmap))?;
        let over = canvas(pixels, |bitmap| draw(CaptureShellRole::Overlay, bitmap))?;
        let opening = canvas(pixels, |bitmap| draw_opening(shell, &layers, scale, pixels.height, bitmap))?;
        let mask = gray_mask(&rotated(&opening, turns)?)?;
        Some(Self {
            size: CGSize { width: native_size.width * scale, height: native_size.height * scale },
            display_rect: rect(
                native_display.origin.x * scale,
                native_display.origin.y * scale,
                native_display.size.width * scale,
                native_display.size.height * scale,
            ),
            under: rotated(&under, turns)?,
            mask,
            over: rotated(&over, turns)?,
        })
    }
}

fn cg_rect(source: &ScreenRect) -> CGRect {
    rect(source.x, source.y, source.width, source.height)
}

/// The shell drawn `turns` clockwise quarter turns from its portrait, brought back to it.
pub(crate) fn native(mut size: CGSize, mut area: CGRect, turns: i64) -> (CGSize, CGRect) {
    // Each clockwise quarter turn maps (x, y) in W×H to (H - y, x) in H×W.
    for _ in 0..(4 - turns.rem_euclid(4)) % 4 {
        area = rect(size.height - (area.origin.y + area.size.height), area.origin.x, area.size.height, area.size.width);
        size = CGSize { width: size.height, height: size.width };
    }
    (size, area)
}

/// The screen's opening in white: its rounded shape, cut by the shell's display masks (shown where
/// a visible mask is, hidden where an occluding one is), as the mirror masks the video.
fn draw_opening(
    shell: &CaptureShell,
    layers: &[(&CaptureShellLayer, Option<Picture>)],
    scale: f64,
    height: f64,
    bitmap: &Bitmap,
) {
    let display = flipped(cg_rect(&shell.display_rect), scale, height);
    let radii = shell.corner_radii.map(|radius| radius * scale);
    bitmap.saved(|| {
        bitmap.clip(&continuous_rounded_rect(display, radii));
        let placed = |layer: &CaptureShellLayer| flipped(cg_rect(&layer.destination_rect), scale, height);
        let masks = || layers.iter().filter(|(layer, _)| layer.role == CaptureShellRole::Mask);
        if !masks().any(|(layer, _)| layer.mask_shows_screen) {
            bitmap.set_fill(&Color::gray(1.0, 1.0));
            bitmap.fill_rect(display);
        } else {
            for (layer, image) in masks().filter(|(layer, _)| layer.mask_shows_screen) {
                if let Some(image) = image {
                    bitmap.draw(image, placed(layer));
                }
            }
        }
        bitmap.set_blend(Blend::DestinationOut);
        for (layer, image) in masks().filter(|(layer, _)| !layer.mask_shows_screen) {
            if let Some(image) = image {
                bitmap.draw(image, placed(layer));
            }
        }
        // White wherever the screen shows, whatever color the masks were.
        bitmap.set_blend(Blend::SourceIn);
        bitmap.set_fill(&Color::gray(1.0, 1.0));
        bitmap.fill_rect(display);
    });
}

/// A rectangle with continuous corners (the curvature the system draws screens with), y up.
/// `radii`: top left, top right, bottom right, bottom left.
fn continuous_rounded_rect(area: CGRect, radii: [f64; 4]) -> Path {
    /// How far along each edge a corner of radius 1 reaches.
    const EXTENT: f64 = 1.528_664_83;
    /// One corner as (along the incoming edge back from the corner, down the outgoing edge), for
    /// radius 1: the entry point, then three cubic segments with the straight joints between them.
    const ENTRY: (f64, f64) = (EXTENT, 0.0);
    const FIRST: [(f64, f64); 3] = [(1.088_493_23, 0.0), (0.868_406_89, 0.0), (0.669_934_27, 0.065_496_00)];
    const JOINT: (f64, f64) = (0.631_493_99, 0.074_911_00);
    const SECOND: [(f64, f64); 3] =
        [(0.372_823_92, 0.169_058_99), (0.169_058_99, 0.372_823_92), (0.074_911_00, 0.631_493_99)];
    const LAST_JOINT: (f64, f64) = (0.065_496_00, 0.669_934_27);
    const THIRD: [(f64, f64); 3] = [(0.0, 0.868_406_89), (0.0, 1.088_493_23), (0.0, EXTENT)];

    let (min_x, min_y) = (area.origin.x, area.origin.y);
    let (max_x, max_y) = (min_x + area.size.width, min_y + area.size.height);
    let longest = area.size.width.min(area.size.height) / 2.0 / EXTENT;
    let [top_left, top_right, bottom_right, bottom_left] = radii.map(|radius| radius.clamp(0.0, longest.max(0.0)));
    // Each corner: its vertex, the direction of the edge arriving at it and of the edge leaving it,
    // going clockwise on screen from the top edge.
    let corners = [
        (CGPoint { x: max_x, y: max_y }, (1.0, 0.0), (0.0, -1.0), top_right),
        (CGPoint { x: max_x, y: min_y }, (0.0, -1.0), (-1.0, 0.0), bottom_right),
        (CGPoint { x: min_x, y: min_y }, (-1.0, 0.0), (0.0, 1.0), bottom_left),
        (CGPoint { x: min_x, y: max_y }, (0.0, 1.0), (1.0, 0.0), top_left),
    ];
    let path = Path::new();
    for (index, (vertex, arriving, leaving, radius)) in corners.into_iter().enumerate() {
        let at = |(back, down): (f64, f64)| CGPoint {
            x: vertex.x - arriving.0 * back * radius + leaving.0 * down * radius,
            y: vertex.y - arriving.1 * back * radius + leaving.1 * down * radius,
        };
        if index == 0 {
            path.move_to(at(ENTRY));
        } else {
            path.line_to(at(ENTRY));
        }
        path.curve_to(at(FIRST[0]), at(FIRST[1]), at(FIRST[2]));
        path.line_to(at(JOINT));
        path.curve_to(at(SECOND[0]), at(SECOND[1]), at(SECOND[2]));
        path.line_to(at(LAST_JOINT));
        path.curve_to(at(THIRD[0]), at(THIRD[1]), at(THIRD[2]));
    }
    path.close();
    path
}

/// A frame-space rect (points, top-left origin) in a y-up context of `height` pixels.
fn flipped(area: CGRect, scale: f64, height: f64) -> CGRect {
    rect(
        area.origin.x * scale,
        height - (area.origin.y + area.size.height) * scale,
        area.size.width * scale,
        area.size.height * scale,
    )
}

fn layer_image(layer: &CaptureShellLayer) -> Option<Picture> {
    let Some(original) = Picture::decode(&layer.data) else {
        let role = match layer.role {
            CaptureShellRole::Underlay => "underlay",
            CaptureShellRole::Overlay => "overlay",
            CaptureShellRole::Mask => "mask",
        };
        LOG.debug("Shell layer image unreadable", &[("role", LogValue::private(role))]);
        return None;
    };
    let (width, height) = (original.width() as f64, original.height() as f64);
    let source = &layer.source_rect;
    // The whole pixels the source rect touches, inside the image.
    let left = source.x.floor().max(0.0);
    let top = source.y.floor().max(0.0);
    let right = (source.x + source.width).ceil().min(width);
    let bottom = (source.y + source.height).ceil().min(height);
    if !(right > left && bottom > top) {
        return None;
    }
    if left == 0.0 && top == 0.0 && right == width && bottom == height {
        return Some(original);
    }
    original.cropped(rect(left, top, right - left, bottom - top))
}

fn canvas(size: CGSize, draw: impl FnOnce(&Bitmap)) -> Option<Picture> {
    let bitmap = Bitmap::rgba(size.width as usize, size.height as usize)?;
    bitmap.set_high_quality();
    draw(&bitmap);
    bitmap.picture()
}

fn gray_mask(image: &Picture) -> Option<Picture> {
    let (width, height) = (image.width(), image.height());
    let bitmap = Bitmap::gray(width, height)?;
    let bounds = rect(0.0, 0.0, width as f64, height as f64);
    bitmap.set_fill(&Color::gray(0.0, 1.0));
    bitmap.fill_rect(bounds);
    bitmap.draw(image, bounds);
    bitmap.picture()
}
