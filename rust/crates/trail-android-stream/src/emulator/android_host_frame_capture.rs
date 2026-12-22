//! The Emulator's host frame over the Session's own gRPC connection (one per generation). An
//! Emulator Trail did not start has no connection (no token): `None`, and the console bridge
//! follows.

use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use trail_android::log::SCREENSHOT;
use trail_android_control::{AndroidEmulatorConnection, AndroidEmulatorScreenPixelFormat};
use trail_base::{TrailErrorCode, TrailResult};
use trail_logging::LogValue;

pub type AndroidEmulatorHostFrameConnectionProvider =
    Arc<dyn Fn() -> TrailResult<Arc<AndroidEmulatorConnection>> + Send + Sync>;

pub struct AndroidEmulatorSessionHostFrameCapture {
    pub connection: AndroidEmulatorHostFrameConnectionProvider,
}

impl AndroidEmulatorSessionHostFrameCapture {
    /// One PNG of the default display; `None` without a control endpoint or while the display is
    /// inactive. Transport failures are errors.
    pub async fn png(&self, _serial: &str, timeout: Duration) -> TrailResult<Option<Bytes>> {
        let emulator = match (self.connection)() {
            Ok(emulator) => emulator,
            Err(error) if error.code == TrailErrorCode::CapabilityUnavailable => {
                SCREENSHOT.debug(
                    "No emulator control connection for the host frame; the console bridge follows",
                    &[("error.code", LogValue::public(error.code.as_str()))],
                );
                return Ok(None);
            }
            Err(error) => return Err(error),
        };
        let frame = emulator
            .screenshot_within(AndroidEmulatorScreenPixelFormat::Png, 0, 0, 0, Some(timeout))
            .await?;
        let usable = frame.format == AndroidEmulatorScreenPixelFormat::Png && !frame.is_empty();
        Ok(usable.then_some(frame.pixels))
    }
}
