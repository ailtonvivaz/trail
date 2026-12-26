use serde::{Deserialize, Serialize};

use crate::basics::{ScreenInfo, ScreenOrientation};

/// The brief form of the screen's geometry: the viewport as `[width, height]` in points, the scale
/// and the orientation. Not in it: pixel size, display, corner radii, ids, timestamps and
/// `metadata`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenInfoBrief {
    #[serde(serialize_with = "crate::numbers")]
    pub viewport: Vec<f64>,
    #[serde(serialize_with = "crate::numbers")]
    pub scale: f64,
    pub orientation: ScreenOrientation,
}

impl From<&ScreenInfo> for ScreenInfoBrief {
    fn from(info: &ScreenInfo) -> Self {
        let viewport = info.geometry.viewport_in_screen_points;
        Self {
            viewport: vec![viewport.width, viewport.height],
            scale: info.geometry.scale,
            orientation: info.geometry.orientation,
        }
    }
}
