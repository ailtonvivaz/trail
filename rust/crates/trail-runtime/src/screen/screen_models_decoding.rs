//! Decoding of the screen models goes through their constructors, so a value read from a file or
//! the wire holds the same invariants as one built here.

use serde::de::Error;
use serde::{Deserialize, Deserializer};

use super::{
    DevicePhysicalOrientation, DevicePosture, ScreenCornerRadii, ScreenDisplay, ScreenGeometry,
    ScreenOrientation, ScreenPixelSize, ScreenPoint, ScreenRect,
};

/// Implements `Deserialize` by reading the raw fields and passing them to `new`.
macro_rules! validated {
    ($model:ident { $($field:ident: $type:ty),+ }) => {
        impl<'de> Deserialize<'de> for $model {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                #[derive(Deserialize)]
                #[serde(rename_all = "camelCase")]
                struct Fields {
                    $($field: $type),+
                }
                let fields = Fields::deserialize(deserializer)?;
                Self::new($(fields.$field),+).map_err(D::Error::custom)
            }
        }
    };
}

validated!(ScreenDisplay {
    identifier: i64,
    panel_count: i64,
    posture: Option<DevicePosture>,
    native_pixel_size: ScreenPixelSize,
    content_rotation: i64
});
validated!(ScreenCornerRadii {
    top_left: f64,
    top_right: f64,
    bottom_right: f64,
    bottom_left: f64
});
validated!(ScreenPoint { x: f64, y: f64 });
validated!(ScreenRect {
    x: f64,
    y: f64,
    width: f64,
    height: f64
});
validated!(ScreenPixelSize {
    width: i64,
    height: i64
});

impl<'de> Deserialize<'de> for ScreenGeometry {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Fields {
            viewport_in_screen_points: ScreenRect,
            pixel_size: Option<ScreenPixelSize>,
            scale: f64,
            orientation: ScreenOrientation,
            device_physical_orientation: Option<DevicePhysicalOrientation>,
            display: Option<ScreenDisplay>,
            corner_radii: Option<ScreenCornerRadii>,
        }
        let fields = Fields::deserialize(deserializer)?;
        let geometry = Self::new(
            fields.viewport_in_screen_points,
            fields.pixel_size,
            fields.scale,
            fields.device_physical_orientation,
            fields.display,
            fields.corner_radii,
        )
        .map_err(D::Error::custom)?;
        if geometry.orientation != fields.orientation {
            return Err(D::Error::custom(
                "Screen orientation does not match the declared viewport.",
            ));
        }
        Ok(geometry)
    }
}
