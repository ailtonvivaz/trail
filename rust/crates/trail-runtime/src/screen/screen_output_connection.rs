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
