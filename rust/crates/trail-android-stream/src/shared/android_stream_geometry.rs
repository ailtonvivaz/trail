//! The geometry a screen stream declares for the video it encodes: the device's declared geometry
//! (viewport in points, display, physical orientation) with the video's own pixel size. Shared by
//! every Android producer so the mirror and the Session agree on coordinates.

use trail_base::{TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{ScreenDisplay, ScreenGeometry, ScreenPixelSize, ScreenRect};

use trail_android::log::STREAM;
use trail_android::single_display::content_rotation;

pub struct AndroidStreamGeometry;

impl AndroidStreamGeometry {
    /// The encoded video is the declared geometry resampled uniformly. When the video has the
    /// declared viewport's shape turned a quarter (the interface turned since it was read), the
    /// viewport turns with it: the shape decides, since an orientation can be unknown. A declared
    /// shape that still cannot describe the video (the other panel of a foldable mid-switch)
    /// derives the viewport from the video at the declared width's scale instead of failing the
    /// stream (logged).
    pub fn encoded(width: i64, height: i64, declared: &ScreenGeometry) -> TrailResult<ScreenGeometry> {
        let declared_viewport = declared.viewport_in_screen_points;
        let turned = Self::is_transposed(&declared_viewport, width, height);
        let mut viewport = ScreenRect::new(
            declared_viewport.x,
            declared_viewport.y,
            if turned { declared_viewport.height } else { declared_viewport.width },
            if turned { declared_viewport.width } else { declared_viewport.height },
        )?;
        let width_scale = width as f64 / viewport.width;
        let height_scale = height as f64 / viewport.height;
        let mut scale = (width_scale + height_scale) / 2.0;
        // The encoder rounds the video's sides (to a multiple of 16 on the Pixel 10 Pro Fold's
        // outer panel: 1080x2364 encoded as 730x1600), so the shared scale can miss a side by more
        // than the pixel ScreenGeometry allows; the video then decides the viewport's height too.
        let rounded_off = (viewport.width * scale - width as f64).abs() > 1.0
            || (viewport.height * scale - height as f64).abs() > 1.0;
        if (width_scale - height_scale).abs() / scale > 0.02 || rounded_off {
            STREAM.debug(
                "android_stream_declared_geometry_other_shape; deriving the viewport",
                &[
                    ("video", LogValue::private(format!("{width}x{height}"))),
                    (
                        "declared",
                        LogValue::private(format!("{}x{}", declared_viewport.width, declared_viewport.height)),
                    ),
                    ("rounded", LogValue::public(rounded_off)),
                ],
            );
            scale = width_scale;
            viewport = ScreenRect::new(viewport.x, viewport.y, viewport.width, height as f64 / width_scale)?;
        }
        let pixel_size = ScreenPixelSize::new(width, height)?;
        // The radii are pixels of the declared picture; the video resamples it uniformly.
        let corner_radii = match (declared.corner_radii, declared.pixel_size) {
            (Some(radii), Some(declared_pixels)) => {
                let declared_width = if turned { declared_pixels.height } else { declared_pixels.width };
                Some(radii.scaled(width as f64 / declared_width as f64)?)
            }
            _ => declared.corner_radii,
        };
        let build = |display: Option<ScreenDisplay>| {
            ScreenGeometry::new(
                viewport,
                Some(pixel_size),
                scale,
                declared.device_physical_orientation,
                display,
                corner_radii,
            )
        };
        match build(declared.display) {
            Err(error) if error.code == TrailErrorCode::ProtocolMismatch => {
                // The declared display is another panel than the video shows: the last frame of the
                // panel the guest just left, redrawn for a turn while the live geometry already
                // names the new panel. The epoch goes without a display rather than ending the
                // stream; the new panel's first frame opens its own epoch with the right one.
                let Some(display) = declared.display else { return Err(error) };
                STREAM.debug(
                    "android_stream_declared_display_other_panel; the epoch goes without a display",
                    &[
                        ("video", LogValue::private(format!("{width}x{height}"))),
                        ("display", LogValue::private(display.identifier)),
                        (
                            "native",
                            LogValue::private(format!(
                                "{}x{}",
                                display.native_pixel_size.width, display.native_pixel_size.height
                            )),
                        ),
                        ("rotation", LogValue::private(display.content_rotation)),
                    ],
                );
                build(None)
            }
            result => result,
        }
    }

    /// `declared` with its display drawn at the epoch's own interface turn. A foldable's display
    /// is read when the epoch starts and can be a turn behind or ahead of the frames (the guest
    /// turns the buffer and the interface apart): the turn the frames were made upright with is
    /// the one they carry, as on a single panel. The geometry's pixel size is left to `encoded`,
    /// which takes the video's.
    pub fn declared(declared: &ScreenGeometry, surface_rotation: i64) -> TrailResult<ScreenGeometry> {
        let Some(display) = declared.display else { return Ok(*declared) };
        if !(0..=3).contains(&surface_rotation) {
            return Ok(*declared);
        }
        let turn = content_rotation(surface_rotation);
        if display.content_rotation == turn {
            return Ok(*declared);
        }
        ScreenGeometry::new(
            declared.viewport_in_screen_points,
            None,
            declared.scale,
            declared.device_physical_orientation,
            Some(ScreenDisplay::new(
                display.identifier,
                display.panel_count,
                display.posture,
                display.native_pixel_size,
                turn,
            )?),
            None,
        )
    }

    /// Whether the video's aspect is closer to the viewport turned a quarter than to it as is.
    pub fn is_transposed(viewport: &ScreenRect, width: i64, height: i64) -> bool {
        if !(viewport.width > 0.0 && viewport.height > 0.0 && width > 0 && height > 0) {
            return false;
        }
        let video = width as f64 / height as f64;
        let direct = viewport.width / viewport.height;
        let turned = viewport.height / viewport.width;
        (turned / video).ln().abs() < (direct / video).ln().abs()
    }

    /// The video is the live geometry resampled uniformly (same orientation: a turn the guest has
    /// not reported yet is a disagreement, not a match).
    /// The encoder rounds each side of the video to an even pixel count, so the side scaled from
    /// the rounded one can miss by more than the rounding: Pixel 10 Pro Fold's cover, 1080×2364,
    /// streams as 730×1600 (730.96 rounded), whose height, read from that width, misses by 2.1.
    /// Either side matching within 2 pixels is the same shape.
    pub fn same_shape(live: &ScreenGeometry, width: i64, height: i64) -> bool {
        let Some(pixel_size) = live.pixel_size else { return false };
        if pixel_size.width <= 0 || pixel_size.height <= 0 {
            return false;
        }
        let height_from_width = pixel_size.height as f64 * width as f64 / pixel_size.width as f64;
        let width_from_height = pixel_size.width as f64 * height as f64 / pixel_size.height as f64;
        (height_from_width - height as f64).abs() <= 2.0 || (width_from_height - width as f64).abs() <= 2.0
    }
}
