//! How numbers are written, and how the runtime's screen types are read back from a document.

use serde::{Deserialize, Deserializer, Serializer, de::Error};
use trail_runtime::{
    DevicePhysicalOrientation, DevicePosture, NormalizedPoint, ScreenCornerRadii, ScreenDisplay,
    ScreenGeometry, ScreenPixelSize, ScreenPoint, ScreenRect,
};

/// An integral double is written without a fraction (`100`, not `100.0`), as every Trail client
/// writes it.
pub(crate) fn number<S: Serializer>(value: &f64, serializer: S) -> Result<S::Ok, S::Error> {
    if value.fract() == 0.0 && value.abs() < 9.0e15 {
        serializer.serialize_i64(*value as i64)
    } else {
        serializer.serialize_f64(*value)
    }
}

#[derive(Deserialize)]
struct RectSource {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

#[derive(Deserialize)]
struct PointSource {
    x: f64,
    y: f64,
}

#[derive(Deserialize)]
struct PixelSource {
    width: i64,
    height: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DisplaySource {
    identifier: i64,
    panel_count: i64,
    posture: Option<DevicePosture>,
    native_pixel_size: PixelSource,
    content_rotation: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RadiiSource {
    top_left: f64,
    top_right: f64,
    bottom_right: f64,
    bottom_left: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GeometrySource {
    viewport_in_screen_points: RectSource,
    pixel_size: Option<PixelSource>,
    scale: f64,
    device_physical_orientation: Option<DevicePhysicalOrientation>,
    display: Option<DisplaySource>,
    corner_radii: Option<RadiiSource>,
}

impl RectSource {
    fn build<E: Error>(self) -> Result<ScreenRect, E> {
        ScreenRect::new(self.x, self.y, self.width, self.height).map_err(E::custom)
    }
}

impl PointSource {
    fn build<E: Error>(self) -> Result<ScreenPoint, E> {
        ScreenPoint::new(self.x, self.y).map_err(E::custom)
    }
}

impl GeometrySource {
    fn build<E: Error>(self) -> Result<ScreenGeometry, E> {
        let pixels = |p: PixelSource| ScreenPixelSize::new(p.width, p.height).map_err(E::custom);
        let display = self
            .display
            .map(|d| {
                ScreenDisplay::new(
                    d.identifier,
                    d.panel_count,
                    d.posture,
                    pixels(d.native_pixel_size)?,
                    d.content_rotation,
                )
                .map_err(E::custom)
            })
            .transpose()?;
        let radii = self
            .corner_radii
            .map(|r| {
                ScreenCornerRadii::new(r.top_left, r.top_right, r.bottom_right, r.bottom_left)
                    .map_err(E::custom)
            })
            .transpose()?;
        ScreenGeometry::new(
            self.viewport_in_screen_points.build()?,
            self.pixel_size.map(pixels).transpose()?,
            self.scale,
            self.device_physical_orientation,
            display,
            radii,
        )
        .map_err(E::custom)
    }
}

pub(crate) fn optional_rect<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<ScreenRect>, D::Error> {
    Option::<RectSource>::deserialize(deserializer)?
        .map(RectSource::build)
        .transpose()
}

pub(crate) fn optional_point<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<ScreenPoint>, D::Error> {
    Option::<PointSource>::deserialize(deserializer)?
        .map(PointSource::build)
        .transpose()
}

pub(crate) fn geometry<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<ScreenGeometry, D::Error> {
    GeometrySource::deserialize(deserializer)?.build()
}

pub(crate) fn optional_geometry<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<ScreenGeometry>, D::Error> {
    Option::<GeometrySource>::deserialize(deserializer)?
        .map(GeometrySource::build)
        .transpose()
}

pub(crate) mod normalized_point {
    use super::*;
    use serde::Serialize;

    #[derive(Serialize)]
    struct Written {
        #[serde(serialize_with = "number")]
        x: f64,
        #[serde(serialize_with = "number")]
        y: f64,
    }

    pub(crate) fn serialize<S: Serializer>(
        point: &NormalizedPoint,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        Written {
            x: point.x,
            y: point.y,
        }
        .serialize(serializer)
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<NormalizedPoint, D::Error> {
        let source = PointSource::deserialize(deserializer)?;
        NormalizedPoint::new(source.x, source.y).map_err(D::Error::custom)
    }
}
