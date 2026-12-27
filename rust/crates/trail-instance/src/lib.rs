//! A temporary app owns its process independently of the Sessions that use it.
//! Only an explicit local ID can resolve it. System device discovery stays unchanged.

mod connection;
mod registry;

use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{NormalizedPoint, PlatformPerceptionObservation, PlatformScreenshot, ScreenGeometry};

pub use registry::{Instances, missing};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InstanceState {
    Ready,
    Discarding,
    CleanupRequired,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Instance {
    pub device_id: DeviceId,
    pub application_id: String,
    pub engine: String,
    pub version: String,
    pub state: InstanceState,
    pub operations: Vec<String>,
}

pub struct OpenedInstance {
    pub application_id: String,
    pub engine: String,
    pub version: String,
    pub control: Arc<dyn InstanceControl>,
}

/// The engine owns launch and recovery. A failed open must roll back its effects or retain
/// durable recovery evidence, including when the client leaves during admission.
#[async_trait]
pub trait InstanceEngine: Send + Sync {
    fn namespace(&self) -> DeviceNamespace;
    async fn recover(&self) -> TrailResult<()>;
    async fn open(&self, build: &Path, id: &DeviceId, cancel: CancellationToken) -> TrailResult<OpenedInstance>;
}

/// A revision is meaningful only to the engine that supplied it. No client picks a revision.
pub struct Surface {
    pub observation: PlatformPerceptionObservation,
    pub revision: u64,
}

#[async_trait]
pub trait InstanceControl: Send + Sync {
    fn ended(&self) -> CancellationToken;
    fn operations(&self) -> Vec<String> {
        ["snapshot", "tap", "take_screenshot"].map(String::from).into()
    }
    async fn geometry(&self) -> TrailResult<ScreenGeometry>;
    async fn tree(&self) -> TrailResult<Surface>;
    async fn screenshot(&self) -> TrailResult<VerifiedCapture>;
    async fn tap(&self, surface: &Surface, point: NormalizedPoint) -> TrailResult<()>;
    async fn discard(&self) -> TrailResult<()>;
}

pub struct VerifiedCapture {
    screenshot: PlatformScreenshot,
    pixels: image::DynamicImage,
}

/// Decode on the blocking pool. A visual wait and an image request use the same checked pixels.
pub async fn screenshot(
    bytes: Vec<u8>,
    geometry: ScreenGeometry,
    expected: Option<&str>,
) -> TrailResult<VerifiedCapture> {
    let expected = expected.map(str::to_owned);
    tokio::task::spawn_blocking(move || decode(bytes, geometry, expected.as_deref()))
        .await
        .map_err(|_| invalid_reply("image_decode"))?
}

fn decode(bytes: Vec<u8>, geometry: ScreenGeometry, expected: Option<&str>) -> TrailResult<VerifiedCapture> {
    let digest = format!("{:x}", Sha256::digest(&bytes));
    if expected.is_some_and(|expected| expected != digest) {
        return Err(invalid_reply("image_digest"));
    }
    let image = PlatformScreenshot::new(bytes, geometry, digest)?;
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(&image.png), image::ImageFormat::Png);
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(8192);
    limits.max_image_height = Some(8192);
    limits.max_alloc = Some(96 * 1024 * 1024);
    reader.limits(limits);
    let pixels = reader.decode().map_err(|_| invalid_reply("image_data"))?;
    Ok(VerifiedCapture { screenshot: image, pixels })
}

pub fn invalid_reply(reason: &str) -> TrailError {
    TrailError::new(TrailErrorCode::RunnerIncompatible, "The app instance engine returned an incompatible response.")
        .detail("reason", reason)
}

pub fn unavailable(reason: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "This operation is unavailable for an app instance.")
        .detail("reason", reason)
}

pub fn cleanup_required() -> TrailError {
    TrailError::new(
        TrailErrorCode::RunnerUnavailable,
        "Trail could not confirm that the app instance was removed. Restore its engine and try again.",
    )
    .detail("reason", "instance_cleanup_required")
}

pub fn disconnected() -> TrailError {
    TrailError::new(TrailErrorCode::SessionStale, "The app instance is no longer connected.")
        .detail("reason", "instance_disconnected")
}

pub fn uncertain() -> TrailError {
    TrailError::new(
        TrailErrorCode::ActionOutcomeUnknown,
        "The engine did not confirm the action. Check the app before trying again.",
    )
    .detail("reason", "instance_action_unconfirmed")
}

#[cfg(test)]
mod instance_tests;
