//! A temporary app owns its process independently of the Sessions that use it.
//! Only an explicit local ID can resolve it. System device discovery stays unchanged.

mod connection;
mod drawing;
mod features;
mod hub;
pub use features::{Axis, Feature, Gesture};
mod owners;
#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
pub mod packages;
mod registry;
mod tools;
mod versions;
pub use tools::{
    CpuTime, Inspection, PermissionChange, ProcessSample, Simulation, SimulationEvents, app_logs, camera, microphone,
    simulated_permission, traffic,
};
pub mod audio;
mod video;

pub use drawing::Drawing;
pub use owners::{check_owner, owner_file, recover_owners};
pub use versions::require_version;
pub use video::{Frame, MAX_FRAME_BYTES, Pacer, Video};

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    InteractivePointerEvent, NormalizedPoint, PlatformPerceptionObservation, PlatformScreenshot, ScreenGeometry,
};

pub use registry::{InstanceLifecycle, Instances, missing};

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
    pub status_bar: Option<StatusBar>,
    pub device_sound: Option<bool>,
    pub loopback_port: Option<std::num::NonZeroU16>,
    pub offline: bool,
}

/// A presentation hint for a clear status area. A new minute changes neither
/// the input coordinate revision nor the encoded screen.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StatusBar {
    pub time: String,
    pub style: &'static str,
    pub tablet: bool,
    pub height: u16,
    pub screen_width: u16,
    pub screen_height: u16,
}

/// Requested preferences, before admission validates the port and resolves recording defaults.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct OpenOptions {
    pub port: Option<i64>,
    pub device_sound: Option<bool>,
    pub default_sound: bool,
    pub metro: bool,
    pub foldable: bool,
    pub offline: Option<bool>,
}

/// Options for a single explicit launch. Localhost stays closed except for the chosen port.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LaunchOptions {
    pub loopback_port: Option<std::num::NonZeroU16>,
    /// Only an explicit per-instance preference overrides changes to Capture settings.
    pub device_sound: Option<bool>,
    /// Use this one port for the trusted JavaScript development server.
    pub metro: bool,
    /// Request the Android profile with a hinge and two displays.
    pub foldable: bool,
    /// Keep the app off every network, or connect it. `None` leaves the choice to the engine, which
    /// says what it did in `OpenedInstance::offline`. An engine that cannot isolate a connected app
    /// refuses `Some(false)`.
    pub offline: Option<bool>,
    /// Whether the app may buffer its own output during this launch.
    pub capture_audio: bool,
}

pub struct OpenedInstance {
    pub application_id: String,
    pub engine: String,
    pub version: String,
    /// What this launch got, not what was asked for.
    pub offline: bool,
    pub control: Arc<dyn InstanceControl>,
}

/// The refusal of a connected launch by an engine that only runs apps offline. `why` is one sentence.
pub fn offline_only(why: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        format!("{why} Leave offline out, or turn it on, and open the app again."),
    )
    .detail("reason", "instance_offline_only")
}

/// The engine owns launch and recovery. A failed open must roll back its effects or retain
/// durable recovery evidence, including when the client leaves during admission.
#[async_trait]
pub trait InstanceEngine: Send + Sync {
    fn namespace(&self) -> DeviceNamespace;
    async fn recover(&self) -> TrailResult<()>;
    async fn open(
        &self,
        build: &Path,
        id: &DeviceId,
        options: LaunchOptions,
        cancel: CancellationToken,
    ) -> TrailResult<OpenedInstance>;
}

/// Metadata of the selected build, retained independently of the original
/// path. An instance never grants access to a device's installation folders.
#[derive(Default)]
pub struct InstanceApplication {
    details: Option<trail_application::ApplicationDetails>,
    pub icon: Option<trail_application::ApplicationIcon>,
}

impl InstanceApplication {
    pub fn from_build(
        mut details: trail_application::ApplicationDetails,
        icon: Option<trail_application::ApplicationIcon>,
    ) -> Self {
        let app = &mut details.application;
        app.bundle_path = None;
        app.is_system = false;
        app.name = Self::display_name(&app.name).unwrap_or(&app.application_id).to_owned();
        for field in [
            &mut app.version,
            &mut app.build,
            &mut details.minimum_os_version,
            &mut details.target_sdk_version,
            &mut details.compile_sdk_version,
            &mut details.xcode_version,
            &mut details.xcode_build,
        ] {
            *field = field.as_deref().and_then(Self::display_name).map(str::to_owned);
        }
        details.url_schemes.retain(|scheme| {
            scheme.len() <= 255
                && scheme.as_bytes().first().is_some_and(u8::is_ascii_alphabetic)
                && scheme.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"+.-".contains(&byte))
        });
        details.url_schemes.truncate(128);
        details.link_domains.retain(|host| {
            !host.is_empty()
                && host.len() <= 255
                && host.bytes().all(|c| c.is_ascii_alphanumeric() || b"-._:*[]".contains(&c))
        });
        details.link_domains.truncate(128);
        details.installed_at = None;
        details.updated_at = None;
        details.data_access = None;
        details.data_container_path = None;
        details.data_size_bytes = None;
        details.distribution = None;
        Self { details: Some(details), icon }
    }

    pub fn name(&self) -> Option<&str> {
        self.details.as_ref().map(|details| details.application.name.as_str())
    }

    fn display_name(value: &str) -> Option<&str> {
        let value = value.trim();
        (!value.is_empty()
            && value.len() <= 512
            && !value.chars().any(char::is_control)
            && !value.starts_with('/')
            && !value.starts_with("file:"))
        .then_some(value)
    }
}

/// A revision is meaningful only to the engine that supplied it. No client picks a revision.
pub struct Surface {
    pub observation: PlatformPerceptionObservation,
    pub revision: u64,
    /// The nodes a touch would not reach now, by index. This is apart from `enabled`: scrolling or waiting can bring
    /// them into reach. `None` when the engine cannot tell.
    pub obstructions: Option<BTreeMap<usize, Obstruction>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Obstruction {
    /// Something else would take the touch: a bar drawn over a row, or the edge of its list.
    Covered,
    /// The control, or the screen it is on, is still moving.
    Moving,
}

#[async_trait]
pub trait InstanceControl: Send + Sync {
    fn ended(&self) -> CancellationToken;
    fn status_bar(&self) -> Option<tokio::sync::watch::Receiver<Option<StatusBar>>> {
        None
    }
    fn application(&self) -> Option<&InstanceApplication> {
        None
    }
    fn operations(&self) -> Vec<String> {
        let mut names = vec!["snapshot", "tap", "take_screenshot", "get_accessibility_tree"];
        if let Some(app) = self.application() {
            names.extend(["list_apps", "get_app.info", "get_app.context"]);
            if app.icon.as_ref().is_some_and(|icon| icon.data.is_some()) {
                names.push("get_app.icon");
            }
        }
        if self.supports_video() {
            names.extend(["screen_stream", "start_video", "stop_video"]);
            if self.supports_audio() {
                names.push("start_video.deviceSound");
            }
        }
        if self.supports_audio() {
            names.extend(["get_sound_output", "set_sound_output"]);
        }
        if self.supports_pointer() {
            names.push("pointer");
        }
        if self.supports_typing() {
            names.push("type_focused");
        }
        for feature in self.features() {
            for operation in feature.operations() {
                if !names.contains(operation) {
                    names.push(operation);
                }
            }
        }
        names.into_iter().map(String::from).collect()
    }
    fn inspection(&self) -> Option<&dyn Inspection> {
        None
    }
    fn simulation(&self) -> Option<&dyn Simulation> {
        None
    }
    fn features(&self) -> Vec<Feature> {
        vec![]
    }
    fn supports(&self, feature: Feature) -> bool {
        self.features().contains(&feature)
    }
    async fn gesture(self: Arc<Self>, _surface: Surface, _gesture: Gesture) -> TrailResult<()> {
        Err(unavailable("instance_gesture"))
    }
    fn validate_text(&self, _text: &str, _replace: bool) -> TrailResult<()> {
        Err(unavailable("instance_edit"))
    }
    async fn edit_at(
        &self,
        _surface: &Surface,
        _point: NormalizedPoint,
        _text: &str,
        _replace: bool,
    ) -> TrailResult<()> {
        Err(unavailable("instance_edit"))
    }
    /// Back can either navigate inside the app or put its launcher activity in the background.
    async fn back(&self) -> TrailResult<trail_runtime::ApplicationSurface> {
        Err(unavailable("go_back"))
    }
    /// What is in front now, asked after a touch on the engine's home screen (`Feature::HomeScreen`).
    async fn front(&self) -> TrailResult<trail_runtime::ApplicationSurface> {
        Err(unavailable("go_home.screen"))
    }
    async fn press_button(&self, _button: trail_runtime::HardwareButton, _hold_ms: u64) -> TrailResult<()> {
        Err(unavailable("press_button"))
    }
    async fn fold_state(&self) -> TrailResult<trail_device::DeviceFoldState> {
        Err(unavailable("get_fold"))
    }
    async fn change_fold(
        &self,
        _request: trail_device::DeviceFoldChangeRequest,
    ) -> TrailResult<trail_device::DeviceFoldState> {
        Err(unavailable("set_fold"))
    }
    async fn drive_fold(&self, _drive: trail_device::DeviceFoldDrive) -> TrailResult<()> {
        Err(unavailable("set_fold"))
    }
    async fn orient(&self, orientation: trail_runtime::DevicePhysicalOrientation) -> TrailResult<()> {
        let axis = Axis::from_orientation(orientation).ok_or_else(|| unavailable("instance_rotation_axis"))?;
        self.rotate(axis).await
    }
    async fn rotate(&self, _axis: Axis) -> TrailResult<()> {
        Err(unavailable("instance_rotation"))
    }
    async fn open_url(&self, _url: &str) -> TrailResult<()> {
        Err(unavailable("instance_url"))
    }
    async fn relaunch(&self) -> TrailResult<()> {
        Err(unavailable("instance_relaunch"))
    }
    async fn activate(&self) -> TrailResult<()> {
        Err(unavailable("instance_activate"))
    }
    fn supports_pointer(&self) -> bool {
        false
    }
    fn supports_typing(&self) -> bool {
        false
    }
    async fn pointer(&self, _event: InteractivePointerEvent) -> TrailResult<()> {
        Err(unavailable("instance_pointer"))
    }
    async fn type_focused(&self, _text: &str) -> TrailResult<()> {
        Err(unavailable("instance_type"))
    }
    fn supports_audio(&self) -> bool {
        false
    }
    async fn audio(&self) -> TrailResult<Box<dyn audio::Source>> {
        Err(unavailable("instance_video_sound"))
    }
    fn supports_video(&self) -> bool {
        false
    }
    async fn video(&self) -> TrailResult<Box<dyn Video>> {
        Err(unavailable("instance_video"))
    }
    async fn geometry(&self) -> TrailResult<ScreenGeometry>;
    async fn tree(&self) -> TrailResult<Surface>;
    /// The hit index, if any, is local to this exact read. Never use it for input.
    async fn inspect(&self, point: Option<NormalizedPoint>) -> TrailResult<(Surface, Option<usize>)> {
        if point.is_some() {
            return Err(unavailable("hitTest"));
        }
        Ok((self.tree().await?, None))
    }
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

/// Why a launch failed is what the person needs, even when its rollback failed too. The owner record
/// stays for the next recovery.
pub fn rolled_back(error: TrailError, rollback: TrailResult<()>) -> TrailError {
    let Err(cleanup) = rollback else { return error };
    registry::LOG
        .notice("Could not roll back an app launch", &[("error.code", trail_logging::LogValue::public(cleanup.code))]);
    error.cause(cleanup.code)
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
