//! The geometry of a physical iPhone's screen, from lockdown (`com.apple.mobile.iTunes`:
//! `ScreenWidth`, `ScreenHeight` in pixels, portrait, and `ScreenScaleFactor`), in panel space.
//!
//! This is the geometry of the VISIBLE screen (1206x2622 at scale 3 on an iPhone 17). The HEVC stream
//! is padded to the encoder's block size (1216x2656 decoded); the padding sits at the right and
//! bottom, so a client shows the top-left `pixel_size` of each decoded frame.

use trail_base::{DeviceId, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::{IosDeviceDisplayInfo, IosDeviceGeneration, IosDeviceGenerationFailure, IosDeviceMirrorError};

static LOG: Logger = Logger::new(Area::Ios, "device-display");

pub struct IosDeviceDisplayGeometry;

impl IosDeviceDisplayGeometry {
    pub fn geometry(info: &IosDeviceDisplayInfo, device_id: &DeviceId) -> TrailResult<ScreenGeometry> {
        let (Some(width), Some(height), Some(scale)) = (info.width_pixels, info.height_pixels, info.scale) else {
            return Err(unreported(device_id));
        };
        if !(width > 0 && height > 0 && scale > 0.0 && scale.is_finite()) {
            return Err(unreported(device_id));
        }
        ScreenRect::new(0.0, 0.0, width as f64 / scale, height as f64 / scale)
            .and_then(|viewport| {
                let pixel_size = ScreenPixelSize::new(width, height)?;
                ScreenGeometry::new(viewport, Some(pixel_size), scale, None, None, None)
            })
            .map_err(|error| {
                LOG.debug(
                    "device screen geometry is incoherent",
                    &[
                        ("device", LogValue::id(device_id)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                IosDeviceMirrorError::unavailable(
                    device_id,
                    "The physical device reported an unusable screen size.",
                    "screen_size_unavailable",
                )
            })
    }

    /// Reads the (cached) screen size from the generation and maps it to the geometry.
    pub async fn resolve(generation: &dyn IosDeviceGeneration, device_id: &DeviceId) -> TrailResult<ScreenGeometry> {
        let info = generation.display_info().await.map_err(|failure| {
            LOG.debug(
                "device screen size could not be read",
                &[
                    ("device", LogValue::id(device_id)),
                    ("error.type", LogValue::error_type(&failure)),
                    ("error", LogValue::error(&failure)),
                ],
            );
            if matches!(failure, IosDeviceGenerationFailure::Unavailable(_)) {
                return IosDeviceMirrorError::disconnected(
                    device_id,
                    "The connection to the physical device was lost.",
                );
            }
            IosDeviceMirrorError::unavailable(
                device_id,
                "The physical device's screen size could not be read. Retry.",
                "screen_size_unreadable",
            )
        })?;
        if !info.issues.is_empty() {
            LOG.debug(
                "device screen size read with issues",
                &[("device", LogValue::id(device_id)), ("issues", LogValue::private(info.issues.join("; ")))],
            );
        }
        Self::geometry(&info, device_id)
    }
}

fn unreported(device_id: &DeviceId) -> trail_base::TrailError {
    IosDeviceMirrorError::unavailable(
        device_id,
        "The physical device did not report its screen size.",
        "screen_size_unavailable",
    )
}
