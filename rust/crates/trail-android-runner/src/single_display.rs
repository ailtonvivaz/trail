//! The display of an Android device with one built-in panel, as its geometry reports it.
//!
//! The interface turns on its own (`Surface.ROTATION_*`), apart from how the device is held: an app
//! that keeps landscape on a device held in portrait draws sideways on the panel. The screen stream
//! and screenshots are upright either way, so the turn travels with the geometry
//! (`content_rotation`), as it does for a foldable's lit panel and an iOS Simulator. A foldable's
//! own display replaces this one.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenDisplay, ScreenGeometry, ScreenPixelSize, ScreenRect};

static LOG: Logger = Logger::new(Area::Android, "display");

pub struct AndroidSingleDisplay;

impl AndroidSingleDisplay {
    /// The default logical display, the only one a single-panel device has.
    pub const IDENTIFIER: i64 = 0;

    /// The panel's display for `upright` pixels drawn at `surface_rotation`. `native` is the panel's
    /// own buffer when the pixels are resampled (an encoded stream is capped in size); without it the
    /// pixels are the panel's.
    pub fn display(
        upright: ScreenPixelSize,
        surface_rotation: i64,
        native: Option<ScreenPixelSize>,
    ) -> TrailResult<ScreenDisplay> {
        if !(0..=3).contains(&surface_rotation) {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android display rotation is not a Surface.ROTATION_* value.",
            ));
        }
        let unturned = if surface_rotation % 2 == 1 {
            ScreenPixelSize::new(upright.height, upright.width)?
        } else {
            upright
        };
        ScreenDisplay::new(
            Self::IDENTIFIER,
            1,
            None,
            native.unwrap_or(unturned),
            Self::content_rotation(surface_rotation),
        )
    }

    /// `Surface.ROTATION_90` draws the interface a quarter turn CLOCKWISE on the panel (the device
    /// turned counter-clockwise), so the native buffer comes upright with a quarter turn
    /// counter-clockwise: three clockwise turns. A foldable's lit panel turns the same way.
    pub fn content_rotation(surface_rotation: i64) -> i64 {
        ((4 - surface_rotation) % 4 + 4) % 4
    }

    /// `geometry` with the display `surface_rotation` stands for; the physical orientation stays.
    /// `native` as in `display`; one that does not have the pixels' shape once turned is not this
    /// panel's and is left out (logged).
    pub fn geometry(
        geometry: ScreenGeometry,
        surface_rotation: i64,
        native: Option<ScreenPixelSize>,
    ) -> TrailResult<ScreenGeometry> {
        let Some(pixel_size) = geometry.pixel_size else { return Ok(geometry) };
        let decorated = |native| {
            ScreenGeometry::new(
                geometry.viewport_in_screen_points,
                Some(pixel_size),
                geometry.scale,
                geometry.device_physical_orientation,
                Some(Self::display(pixel_size, surface_rotation, native)?),
                geometry.corner_radii,
            )
        };
        let Some(native) = native else { return decorated(None) };
        match decorated(Some(native)) {
            Err(error) if error.code == TrailErrorCode::ProtocolMismatch => {
                LOG.debug(
                    "android_single_display_native_other_shape",
                    &[
                        ("native", LogValue::private(format!("{}x{}", native.width, native.height))),
                        ("pixels", LogValue::private(format!("{}x{}", pixel_size.width, pixel_size.height))),
                        ("rotation", LogValue::private(surface_rotation)),
                    ],
                );
                decorated(None)
            }
            result => result,
        }
    }

    /// The panel's own buffer as `geometry` knows it: its display's, else its full pixels turned back
    /// by `surface_rotation` (a quarter turn swaps the sides). `None` without pixels. A buffer that
    /// does not fit the pixels it is attached to is left out there (`geometry`), so a geometry read
    /// before a turn never lends its shape.
    pub fn native_pixel_size(geometry: &ScreenGeometry, surface_rotation: i64) -> Option<ScreenPixelSize> {
        if let Some(display) = geometry.display {
            return Some(display.native_pixel_size);
        }
        let pixels = geometry.pixel_size?;
        if surface_rotation % 2 != 1 {
            return Some(pixels);
        }
        match ScreenPixelSize::new(pixels.height, pixels.width) {
            Ok(size) => Some(size),
            Err(error) => {
                LOG.debug("android_single_display_native_unturned", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    /// The panel at rest, interface unturned: the geometry a single-panel device's shell is drawn
    /// for. The AVD skin's artwork is the device in its natural orientation (most skins declare only
    /// that layout), and every client turns the picture into it by the live `content_rotation`. A
    /// foldable's geometry is returned as is: its posture picks its own artwork.
    pub fn natural(geometry: ScreenGeometry) -> TrailResult<ScreenGeometry> {
        let Some(display) = geometry.display else { return Ok(geometry) };
        if display.is_foldable() || display.content_rotation == 0 {
            return Ok(geometry);
        }
        let native = display.native_pixel_size;
        ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, native.width as f64 / geometry.scale, native.height as f64 / geometry.scale)?,
            Some(native),
            geometry.scale,
            geometry.device_physical_orientation,
            Some(ScreenDisplay::new(display.identifier, 1, None, native, 0)?),
            // The radii are in the upright (interface) picture; the panel at rest is that picture
            // turned back by `content_rotation`.
            geometry.corner_radii.map(|radii| radii.turned(-display.content_rotation)),
        )
    }

    /// The same geometry without its display.
    pub fn without_display(geometry: ScreenGeometry) -> TrailResult<ScreenGeometry> {
        if geometry.display.is_none() {
            return Ok(geometry);
        }
        ScreenGeometry::new(
            geometry.viewport_in_screen_points,
            geometry.pixel_size,
            geometry.scale,
            geometry.device_physical_orientation,
            None,
            geometry.corner_radii,
        )
    }
}
