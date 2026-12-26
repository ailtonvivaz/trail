//! Sizes, rects, turns and radii of a shell. Everything is in frame pixels with a top-left origin.

use trail_runtime::{
    DeviceFrameButton, DeviceFrameCornerRadii, DevicePhysicalOrientation, HardwareButton, ScreenGeometry,
    ScreenOrientation, ScreenPixelSize, ScreenRect,
};

use crate::chrome_manifest::{
    ButtonAlign, ButtonAnchor, DeviceKitButton, DeviceKitNineSliceSizing, DeviceKitNineSliceStrategy,
};
use crate::chrome_source::DeviceKitFrameSource;
use crate::error::{FrameResult, IosDeviceFrameResolutionError};
use crate::rendering::{IosDeviceFrameRaster, IosDeviceFrameRotation};

/// Raster pixels per chrome point.
pub(crate) const RENDER_SCALE: f64 = 2.0;

/// A panel's screen corner radii in points, in its native buffer orientation.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DeviceFrameNativeRadii {
    pub upper_left: f64,
    pub upper_right: f64,
    pub lower_right: f64,
    pub lower_left: f64,
}

impl DeviceFrameNativeRadii {
    /// Brings the radii to the upright orientation the frame is drawn in and converts points to
    /// frame pixels. `quarter_turns` is `ScreenDisplay::content_rotation`: clockwise quarter turns
    /// from the native buffer to upright. Each clockwise turn carries a corner to the next one
    /// clockwise (upper-left → upper-right → lower-right → lower-left → upper-left), so the radius
    /// that sat on the lower-left corner ends up on the upper-left one. The artwork rotation
    /// orients the shell to this same upright frame, so no further turn applies.
    pub fn upright_corner_radii(
        &self,
        quarter_turns: i64,
        pixels_per_point: f64,
    ) -> Result<DeviceFrameCornerRadii, trail_base::TrailError> {
        let mut corners = [self.upper_left, self.upper_right, self.lower_right, self.lower_left];
        corners.rotate_right(quarter_turns.rem_euclid(4) as usize);
        DeviceFrameCornerRadii::new(
            corners[0] * pixels_per_point,
            corners[1] * pixels_per_point,
            corners[2] * pixels_per_point,
            corners[3] * pixels_per_point,
        )
    }
}

#[derive(Debug, Clone)]
pub(crate) struct NineSlicePlan {
    /// The whole picture: the body plus the padding the buttons poke out into.
    pub frame_size: ScreenPixelSize,
    /// The body (the device's casing) inside the frame, past the padding.
    pub body_rect: ScreenRect,
    pub display_rect: ScreenRect,
    /// The thinnest bezel between the body's edge and the screen.
    pub bezel_inset: f64,
    pub rotation: IosDeviceFrameRotation,
}

#[derive(Debug, Clone)]
pub(crate) struct NaturalFrame {
    pub raster: IosDeviceFrameRaster,
    pub frame_size: ScreenPixelSize,
    pub display_rect: ScreenRect,
    /// The thinnest bezel between the body's edge and the screen.
    pub bezel_inset: f64,
    pub rotation: IosDeviceFrameRotation,
    /// Pressable buttons in the natural (unturned) frame.
    pub buttons: Vec<DeviceFrameButton>,
}

impl NaturalFrame {
    /// Whether the screen sits with the same margin on every axis. A composite drawn for a taller
    /// or wider screen than the display leaves a thick bezel on one axis and a thin one on the
    /// other, which no real device has: a margin within one point of each other is rounding.
    pub(crate) fn is_evenly_framed(&self) -> bool {
        (self.display_rect.x - self.display_rect.y).abs() <= RENDER_SCALE
    }
}

pub(crate) fn pixel_size(width: f64, height: f64) -> FrameResult<ScreenPixelSize> {
    let fits = |value: f64| value.is_finite() && value > 0.0 && value <= i64::MAX as f64;
    if !(fits(width) && fits(height)) {
        return Err(IosDeviceFrameResolutionError::RasterizationFailed);
    }
    Ok(ScreenPixelSize::new(width.round() as i64, height.round() as i64)?)
}

pub(crate) fn rect(x: i64, y: i64, width: i64, height: i64) -> FrameResult<ScreenRect> {
    Ok(ScreenRect::new(x as f64, y as f64, width as f64, height as f64)?)
}

fn artwork_pixels(points: f64) -> FrameResult<i64> {
    let value = points * RENDER_SCALE;
    if !(value.is_finite() && value > 0.0 && value <= i64::MAX as f64) {
        return Err(IosDeviceFrameResolutionError::InvalidNineSlice);
    }
    Ok(value.round() as i64)
}

/// Padding may be zero (an iPad pads only two sides).
pub(crate) fn padding_pixels(points: f64) -> FrameResult<i64> {
    if points == 0.0 { Ok(0) } else { artwork_pixels(points) }
}

pub(crate) fn signed_artwork_pixels(points: f64) -> FrameResult<i64> {
    let value = points * RENDER_SCALE;
    if !(value.is_finite() && value >= i64::MIN as f64 && value <= i64::MAX as f64) {
        return Err(IosDeviceFrameResolutionError::InvalidNineSlice);
    }
    Ok(value.round() as i64)
}

fn screen_artwork_size(geometry: &ScreenGeometry) -> FrameResult<ScreenPixelSize> {
    pixel_size(
        geometry.viewport_in_screen_points.width * RENDER_SCALE,
        geometry.viewport_in_screen_points.height * RENDER_SCALE,
    )
}

/// The display's size as the unturned artwork holds it.
fn natural_display(current: ScreenPixelSize, rotation: IosDeviceFrameRotation) -> FrameResult<ScreenPixelSize> {
    Ok(if rotation.swaps_dimensions() { ScreenPixelSize::new(current.height, current.width)? } else { current })
}

pub(crate) fn rotation(geometry: &ScreenGeometry, requires_quarter_turn: bool) -> IosDeviceFrameRotation {
    // A single display's shell follows the interface it holds; a turn the interface refused
    // (portrait-only apps, upside down on an iPhone) is the client's to show, from the physical
    // orientation, by turning shell and screen together.
    if let Some(display) = geometry.display.filter(|display| !display.is_foldable()) {
        return match display.content_rotation {
            1 => IosDeviceFrameRotation::Clockwise,
            2 => IosDeviceFrameRotation::UpsideDown,
            3 => IosDeviceFrameRotation::Counterclockwise,
            _ => IosDeviceFrameRotation::None,
        };
    }
    if requires_quarter_turn {
        // The host geometry stays authoritative before a physical-orientation callback arrives:
        // clockwise until the next geometry says otherwise.
        return match geometry.device_physical_orientation {
            Some(DevicePhysicalOrientation::LandscapeLeft) => IosDeviceFrameRotation::Counterclockwise,
            _ => IosDeviceFrameRotation::Clockwise,
        };
    }
    if geometry.device_physical_orientation == Some(DevicePhysicalOrientation::PortraitUpsideDown) {
        IosDeviceFrameRotation::UpsideDown
    } else {
        IosDeviceFrameRotation::None
    }
}

/// The turn of a shell drawn from upright pieces.
pub(crate) fn interface_rotation(geometry: &ScreenGeometry) -> IosDeviceFrameRotation {
    rotation(geometry, geometry.orientation == ScreenOrientation::Landscape)
}

pub(crate) fn natural_composite_frame(
    raster: IosDeviceFrameRaster,
    geometry: &ScreenGeometry,
) -> FrameResult<NaturalFrame> {
    let current = screen_artwork_size(geometry)?;
    let size = raster.pixel_size;
    let rotation = rotation(geometry, (size.width > size.height) != (current.width > current.height));
    let display = natural_display(current, rotation)?;
    if !(size.width >= display.width && size.height >= display.height) {
        return Err(IosDeviceFrameResolutionError::GeometryDoesNotFitArtwork);
    }
    let display_rect = ScreenRect::new(
        (size.width - display.width) as f64 / 2.0,
        (size.height - display.height) as f64 / 2.0,
        display.width as f64,
        display.height as f64,
    )?;
    Ok(NaturalFrame {
        raster,
        frame_size: size,
        display_rect,
        bezel_inset: display_rect.x.min(display_rect.y),
        rotation,
        buttons: Vec::new(),
    })
}

/// The uniform scale that makes a composite's screen area (the artwork minus its bezel insets)
/// cover the display, or `None` when the insets leave no screen area or none is needed.
pub(crate) fn composite_upscale(
    size: ScreenPixelSize,
    sizing: &DeviceKitNineSliceSizing,
    geometry: &ScreenGeometry,
) -> FrameResult<Option<f64>> {
    let display = screen_artwork_size(geometry)?;
    let (display_width, display_height) = if (size.width > size.height) == (display.width > display.height) {
        (display.width, display.height)
    } else {
        (display.height, display.width)
    };
    let screen_width = size.width as f64 - (sizing.left_width + sizing.right_width) * RENDER_SCALE;
    let screen_height = size.height as f64 - (sizing.top_height + sizing.bottom_height) * RENDER_SCALE;
    if !(screen_width > 0.0 && screen_height > 0.0) {
        return Ok(None);
    }
    let scale = (display_width as f64 / screen_width).max(display_height as f64 / screen_height);
    Ok((scale.is_finite() && scale > 1.0).then_some(scale))
}

pub(crate) fn nine_slice_plan(
    geometry: &ScreenGeometry,
    nine_slice: &DeviceKitNineSliceStrategy,
) -> FrameResult<NineSlicePlan> {
    let sizing = &nine_slice.sizing;
    let padding = &nine_slice.padding;
    let current = screen_artwork_size(geometry)?;
    let rotation = interface_rotation(geometry);
    let display = natural_display(current, rotation)?;
    let left = artwork_pixels(sizing.left_width)?;
    let right = artwork_pixels(sizing.right_width)?;
    let top = artwork_pixels(sizing.top_height)?;
    let bottom = artwork_pixels(sizing.bottom_height)?;
    let padding_left = padding_pixels(padding.left)?;
    let padding_right = padding_pixels(padding.right)?;
    let padding_top = padding_pixels(padding.top)?;
    let padding_bottom = padding_pixels(padding.bottom)?;
    let sum = |values: &[i64]| {
        values
            .iter()
            .try_fold(0i64, |total, value| total.checked_add(*value))
            .ok_or(IosDeviceFrameResolutionError::InvalidNineSlice)
    };
    let body_width = sum(&[display.width, left, right])?;
    let body_height = sum(&[display.height, top, bottom])?;
    Ok(NineSlicePlan {
        frame_size: ScreenPixelSize::new(
            sum(&[body_width, padding_left, padding_right])?,
            sum(&[body_height, padding_top, padding_bottom])?,
        )?,
        body_rect: rect(padding_left, padding_top, body_width, body_height)?,
        display_rect: rect(padding_left + left, padding_top + top, display.width, display.height)?,
        bezel_inset: left.min(right).min(top).min(bottom) as f64,
        rotation,
    })
}

pub(crate) fn derived_corner_radii(
    source: &DeviceKitFrameSource,
    bezel_inset: f64,
) -> FrameResult<DeviceFrameCornerRadii> {
    let outer_x = source.outer_corner_radius_x.max(0.0) * RENDER_SCALE;
    let outer_y = source.outer_corner_radius_y.max(0.0) * RENDER_SCALE;
    let radius = (outer_x.min(outer_y) - bezel_inset).max(0.0);
    Ok(DeviceFrameCornerRadii::new(radius, radius, radius, radius)?)
}

/// Where `rect` of a `frame_size` picture lands once the picture turns by `rotation`.
pub(crate) fn rotated_rect(
    rect: &ScreenRect,
    frame_size: ScreenPixelSize,
    rotation: IosDeviceFrameRotation,
) -> FrameResult<ScreenRect> {
    let (width, height) = (frame_size.width as f64, frame_size.height as f64);
    Ok(match rotation {
        IosDeviceFrameRotation::None => *rect,
        IosDeviceFrameRotation::Clockwise => {
            ScreenRect::new(height - rect.y - rect.height, rect.x, rect.height, rect.width)?
        }
        IosDeviceFrameRotation::Counterclockwise => {
            ScreenRect::new(rect.y, width - rect.x - rect.width, rect.height, rect.width)?
        }
        IosDeviceFrameRotation::UpsideDown => {
            ScreenRect::new(width - rect.x - rect.width, height - rect.y - rect.height, rect.width, rect.height)?
        }
    })
}

/// A button's place along its edge, for ordering buttons of one edge: a side edge measures from
/// the top; a top or bottom edge from its `align` end.
fn position_along_edge(button: &DeviceKitButton) -> f64 {
    if matches!(button.anchor, ButtonAnchor::Left | ButtonAnchor::Right) {
        return button.y;
    }
    match button.align {
        ButtonAlign::Trailing => 1_000_000.0 + button.x,
        ButtonAlign::Center => 500_000.0 + button.x,
        ButtonAlign::Leading => button.x,
    }
}

/// Whether iPadOS has swapped the volume buttons' jobs with the device turned by `rotation`. It
/// gives the job by place, measured on a live iPad Pro 13-inch (M5): on a top or bottom edge the
/// right one raises, on a left or right edge the upper one. So the upright pair (volume-up above)
/// swaps held landscape left and upside down, not in portrait or landscape right.
pub(crate) fn chrome_volume_jobs_swapped(buttons: &[DeviceKitButton], rotation: IosDeviceFrameRotation) -> bool {
    let find = |wanted: HardwareButton| buttons.iter().find(|button| button.button == Some(wanted));
    let (Some(up), Some(down)) = (find(HardwareButton::VolumeUp), find(HardwareButton::VolumeDown)) else {
        return false;
    };
    if up.anchor != down.anchor {
        return false;
    }
    let side_edge = matches!(up.anchor, ButtonAnchor::Left | ButtonAnchor::Right);
    volume_jobs_swapped(side_edge, position_along_edge(up), position_along_edge(down), rotation)
}

/// `up_along`/`down_along`: each button's place along its upright edge, growing down a side edge or
/// rightward along a top or bottom one.
pub fn volume_jobs_swapped(
    on_side_edge: bool,
    up_along: f64,
    down_along: f64,
    rotation: IosDeviceFrameRotation,
) -> bool {
    let along = up_along - down_along;
    // From volume-down to volume-up, upright, then turned as the frame is (y grows down).
    let (dx, dy) = if on_side_edge { (0.0, along) } else { (along, 0.0) };
    let (dx, dy) = match rotation {
        IosDeviceFrameRotation::None => (dx, dy),
        IosDeviceFrameRotation::Clockwise => (-dy, dx),
        IosDeviceFrameRotation::Counterclockwise => (dy, -dx),
        IosDeviceFrameRotation::UpsideDown => (-dx, -dy),
    };
    if f64::abs(dx) > f64::abs(dy) { dx < 0.0 } else { dy > 0.0 }
}
