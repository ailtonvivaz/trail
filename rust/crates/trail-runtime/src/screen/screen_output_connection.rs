//! What a Session connection offers to read the screen.

use async_trait::async_trait;
use trail_base::TrailError;

use super::{PlatformScreenshot, ScreenGeometry};
use crate::session::DeviceSessionConnection;

#[async_trait]
pub trait ScreenOutputConnection: DeviceSessionConnection {
    async fn screen_geometry(&self) -> Result<ScreenGeometry, TrailError>;
    async fn capture_screenshot(&self) -> Result<PlatformScreenshot, TrailError>;
}

/// An upright, native-resolution frame before video compression. Rows are packed RGBA8.
pub struct LiveScreenFrame {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

/// A live display whose current pixels can be sampled during a gesture.
#[async_trait]
pub trait LiveScreenFrameConnection: DeviceSessionConnection {
    async fn live_screen_frame(&self, geometry: ScreenGeometry) -> Result<LiveScreenFrame, TrailError>;
}
