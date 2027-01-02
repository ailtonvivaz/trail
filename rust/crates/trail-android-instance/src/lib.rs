//! A local Android app Session backed by a separately installed runtime.

#![cfg(unix)]

mod audio;
mod camera;
mod channel;
mod drawing;
mod fold;
mod gestures;
mod input;
mod inspection;
mod lifecycle;
#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
mod setup;
mod simulation;
mod storage;
mod surface;
mod video;

use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailResult};
use trail_host::DaemonSecureFile;
use trail_instance::{
    InstanceControl, InstanceEngine, OpenedInstance, Surface, VerifiedCapture, cleanup_required, disconnected,
    invalid_reply, screenshot,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{NormalizedPoint, ScreenGeometry};

use channel::Channel;
use lifecycle::Running;
use storage::{Journal, Package};

static LOG: Logger = Logger::new(Area::Runtime, "android-instance");

pub struct AndroidInstanceEngine {
    package: Package,
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    managed: Option<trail_instance::packages::EnginePackage>,
    directory: PathBuf,
    clock: SharedClock,
}

impl AndroidInstanceEngine {
    pub fn new(directory: PathBuf, clock: SharedClock) -> Self {
        Self {
            package: Package::configured(),
            directory,
            clock,
            #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
            managed: None,
        }
    }

    /// Keeps an engine that Trail installed in place while an app uses it.
    async fn lease(&self) -> Option<tokio::sync::OwnedRwLockReadGuard<()>> {
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        if let Some(package) = &self.managed {
            return Some(package.lease().await);
        }
        None
    }
}

#[async_trait]
impl InstanceEngine for AndroidInstanceEngine {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidInstance
    }

    async fn recover(&self) -> TrailResult<()> {
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        if let Some(package) = &self.managed {
            package.sweep().await;
        }
        trail_instance::recover_owners(&self.directory, |file| lifecycle::recover(file, self.clock.clone())).await
    }

    async fn open(
        &self,
        build: &Path,
        id: &DeviceId,
        options: trail_instance::LaunchOptions,
        cancel: CancellationToken,
    ) -> TrailResult<OpenedInstance> {
        if !cfg!(target_os = "macos") && options.loopback_port.is_some() {
            return Err(trail_instance::unavailable("instance_loopback_port"));
        }
        if !cfg!(target_os = "macos") && options.offline == Some(false) {
            return Err(trail_instance::offline_only(
                "Android app instances run without internet on this computer, where nothing keeps a connected app away from your files.",
            ));
        }
        let usage = self.lease().await;
        let engine = self.package.clone();
        let file = trail_instance::owner_file(&self.directory, id)?;
        let recovery = file.clone();
        let name = id.native_identifier().to_owned();
        let apk = build.to_owned();
        let (version, (journal, app, application, declarations)) = tokio::task::spawn_blocking(move || {
            let version = engine.verify()?;
            Ok::<_, trail_base::TrailError>((version, Journal::prepare(file, name, &apk)?))
        })
        .await
        .map_err(|_| cleanup_required())??;
        if cancel.is_cancelled() {
            lifecycle::clear(journal).await?;
            return Err(lifecycle::cancelled());
        }
        let running = match Running::launch(&self.package, journal, options).await {
            Ok(running) => running,
            Err(error) => {
                LOG.debug("Rolling back Android startup", &[("error.code", LogValue::public(error.code))]);
                let rollback = lifecycle::recover(recovery, self.clock.clone()).await;
                return Err(trail_instance::rolled_back(error, rollback));
            }
        };
        let fold = options.foldable.then(|| Arc::new(fold::Profile::new(self.clock.clone())));
        let start = async {
            let (port, mut channel) = running.ready(self.clock.clone(), &cancel).await?;
            channel.fold = fold.clone();
            channel.screen().await?;
            surface::revision(&mut channel).await?;
            let data = inspection::data::open(&running, &app, &mut channel).await;
            if cancel.is_cancelled() {
                return Err(lifecycle::cancelled());
            }
            let network = inspection::network::available(&running, port).await;
            let camera = camera::admit(&mut channel).await?;
            Ok((port, channel, data, network, camera))
        }
        .await;
        match start {
            Ok((port, channel, data, network, camera)) => Ok(OpenedInstance {
                application_id: app.clone(),
                engine: "apksim".into(),
                version,
                offline: lifecycle::offline(options),
                control: Arc::new(Control {
                    _usage: usage,
                    application,
                    declarations,
                    permission_decisions: Mutex::default(),
                    network,
                    camera,
                    fold,
                    initial_zone: Default::default(),
                    cpu: Mutex::default(),
                    data,
                    drawing: drawing::control(port, running.journal.record.token.clone()),
                    clock: self.clock.clone(),
                    running,
                    app,
                    port,
                    channel: Mutex::new(Some(channel)),
                    contact: Mutex::new(None),
                }),
            }),
            Err(error) => {
                LOG.debug("Rolling back Android admission", &[("error.code", LogValue::public(error.code))]);
                let rollback = running.discard().await;
                Err(trail_instance::rolled_back(error, rollback))
            }
        }
    }
}

struct Control {
    _usage: Option<tokio::sync::OwnedRwLockReadGuard<()>>,
    drawing: Arc<trail_instance::Drawing>,
    clock: SharedClock,
    application: trail_instance::InstanceApplication,
    declarations: Vec<String>,
    permission_decisions: Mutex<simulation::PermissionDecisions>,
    network: inspection::network::Support,
    fold: Option<Arc<fold::Profile>>,
    camera: Option<Mutex<camera::State>>,
    initial_zone: std::sync::OnceLock<String>,
    cpu: Mutex<trail_instance::CpuTime>,
    data: Option<inspection::data::Storage>,
    running: Running,
    app: String,
    port: u16,
    channel: Mutex<Option<Channel>>,
    contact: Mutex<Option<input::Contact>>,
}

impl Control {
    async fn exchange<T>(&self, body: impl AsyncFnOnce(&mut Channel) -> TrailResult<T>) -> TrailResult<T> {
        let mut slot = self.channel.lock().await;
        if self.running.ended.is_cancelled() {
            return Err(disconnected());
        }
        let mut channel = match slot.take() {
            Some(channel) => channel,
            None => lifecycle::connect(&self.running.journal, self.port).await?,
        };
        channel.fold = self.fold.clone();
        channel.name = self.application.name().map(str::to_owned);
        let result = body(&mut channel).await?;
        *slot = Some(channel);
        Ok(result)
    }

    async fn display(&self, channel: &mut Channel) -> TrailResult<surface::Display> {
        Ok(channel.screen().await?.1)
    }
}

#[async_trait]
impl InstanceControl for Control {
    fn application(&self) -> Option<&trail_instance::InstanceApplication> {
        Some(&self.application)
    }

    fn ended(&self) -> CancellationToken {
        self.running.ended.clone()
    }

    fn inspection(&self) -> Option<&dyn trail_instance::Inspection> {
        Some(self)
    }

    fn simulation(&self) -> Option<&dyn trail_instance::Simulation> {
        Some(self)
    }

    fn features(&self) -> Vec<trail_instance::Feature> {
        use trail_instance::Feature;
        let mut features = gestures::features();
        features.extend(simulation::features(&self.declarations));
        features.extend([Feature::Performance, Feature::Logs]);
        if self.data.is_some() {
            features.push(Feature::AppData);
        }
        if self.fold.is_some() {
            features.push(Feature::Fold);
        }
        if self.camera.is_some() {
            features.extend([Feature::Camera, Feature::CameraClear, Feature::CameraPreview]);
        }
        if self.network.traffic {
            features.push(Feature::Network);
            if self.network.connectivity {
                features.push(Feature::AppConnectivity);
            }
        }
        features
    }

    async fn gesture(self: Arc<Self>, surface: Surface, gesture: trail_instance::Gesture) -> TrailResult<()> {
        self.perform_gesture(surface, gesture).await
    }

    fn validate_text(&self, text: &str, replace: bool) -> TrailResult<()> {
        if replace && text.is_empty() {
            return Ok(());
        }
        input::type_command(text).map(drop)
    }

    async fn edit_at(&self, surface: &Surface, point: NormalizedPoint, text: &str, replace: bool) -> TrailResult<()> {
        let contact = self.contact.lock().await;
        if contact.is_some() {
            return Err(trail_instance::unavailable("instance_pointer_busy"));
        }
        self.exchange(async |channel| {
            let display = self.display(channel).await?;
            let (x, y) = display.pixels(point);
            let editor = if replace {
                let fields = channel.command("ui find field=true visible=true limit=4096").await?;
                Some(surface::editor_at(&fields, x, y)?)
            } else {
                None
            };
            if display.geometry != surface.observation.geometry || surface::revision(channel).await? != surface.revision
            {
                return Err(surface::stale_input());
            }
            channel.tap(x, y).await?;
            match editor {
                Some(editor) => channel.replace_focused(editor, text).await,
                None => channel.input(&input::type_command(text)?).await,
            }
        })
        .await
    }

    async fn back(&self) -> TrailResult<trail_runtime::ApplicationSurface> {
        let contact = self.contact.lock().await;
        if contact.is_some() {
            return Err(trail_instance::unavailable("instance_pointer_busy"));
        }
        self.exchange(async |channel| channel.back(&self.app).await).await
    }

    async fn front(&self) -> TrailResult<trail_runtime::ApplicationSurface> {
        self.exchange(async |channel| channel.front(&self.app).await).await
    }

    async fn press_button(&self, button: trail_runtime::HardwareButton, hold_ms: u64) -> TrailResult<()> {
        let command = gestures::button_command(button, hold_ms)?;
        self.exchange(async |channel| channel.input(command).await).await
    }

    async fn fold_state(&self) -> TrailResult<trail_device::DeviceFoldState> {
        self.read_fold().await
    }

    async fn change_fold(
        &self,
        request: trail_device::DeviceFoldChangeRequest,
    ) -> TrailResult<trail_device::DeviceFoldState> {
        self.move_fold(request).await
    }

    async fn drive_fold(&self, drive: trail_device::DeviceFoldDrive) -> TrailResult<()> {
        self.drive_panel(drive).await
    }

    async fn orient(&self, orientation: trail_runtime::DevicePhysicalOrientation) -> TrailResult<()> {
        if self.fold.is_some() {
            return self.turn_panel(orientation).await;
        }
        self.turn(
            trail_instance::Axis::from_orientation(orientation)
                .ok_or_else(|| trail_instance::unavailable("instance_rotation_axis"))?,
        )
        .await
    }

    async fn rotate(&self, axis: trail_instance::Axis) -> TrailResult<()> {
        self.turn(axis).await
    }

    async fn open_url(&self, url: &str) -> TrailResult<()> {
        self.exchange(async |channel| {
            let result = channel.command(&format!("open {url}")).await?;
            if result.strip_prefix("opening in ").is_none_or(str::is_empty) {
                return Err(trail_instance::uncertain());
            }
            Ok(())
        })
        .await
    }

    // Restart the activity stack. The runtime keeps the application object
    // and persistent data, including permission grants, in this process.
    async fn relaunch(&self) -> TrailResult<()> {
        self.exchange(async |channel| {
            let reply = channel.command("restart").await?;
            if reply.strip_prefix("ok, ").is_none_or(str::is_empty) {
                return Err(trail_instance::uncertain());
            }
            Ok(())
        })
        .await
    }

    async fn activate(&self) -> TrailResult<()> {
        self.exchange(async |channel| match channel.command("resume").await?.as_str() {
            "ok" | "not hidden" => Ok(()),
            _ => Err(trail_instance::uncertain()),
        })
        .await
    }

    fn supports_pointer(&self) -> bool {
        true
    }
    fn supports_typing(&self) -> bool {
        true
    }

    async fn pointer(&self, event: trail_runtime::InteractivePointerEvent) -> TrailResult<()> {
        self.touch(event).await
    }

    async fn type_focused(&self, text: &str) -> TrailResult<()> {
        let command = input::type_command(text)?;
        self.exchange(async |channel| {
            self.display(channel).await?;
            channel.input(&command).await
        })
        .await
    }

    fn supports_audio(&self) -> bool {
        true
    }

    async fn audio(&self) -> TrailResult<Box<dyn trail_instance::audio::Source>> {
        let channel = lifecycle::connect(&self.running.journal, self.port).await?;
        audio::open(channel, self.running.ended.clone()).await
    }

    fn supports_video(&self) -> bool {
        true
    }

    async fn video(&self) -> TrailResult<Box<dyn trail_instance::Video>> {
        let mut channel = lifecycle::connect(&self.running.journal, self.port).await?;
        let profile = self.fold.as_ref().map(|fold| fold.changes());
        let geometry =
            if profile.is_some() { self.geometry().await? } else { self.display(&mut channel).await?.geometry };
        video::open(channel, geometry, profile, self.drawing.clone()).await
    }

    async fn geometry(&self) -> TrailResult<ScreenGeometry> {
        self.exchange(async |channel| Ok(self.display(channel).await?.geometry)).await
    }

    async fn tree(&self) -> TrailResult<Surface> {
        self.exchange(async |channel| surface::observe(&self.app, channel).await).await
    }

    async fn inspect(&self, point: Option<NormalizedPoint>) -> TrailResult<(Surface, Option<usize>)> {
        self.exchange(async |channel| surface::inspect(&self.app, channel, point).await).await
    }

    async fn screenshot(&self) -> TrailResult<VerifiedCapture> {
        let (bytes, geometry) = self
            .exchange(async |channel| {
                let display = self.display(channel).await?;
                let output = self.running.journal.output()?;
                let path = output.join(format!("{}.png", uuid::Uuid::new_v4().simple()));
                let result = channel.command(&format!("shot {}", path.display())).await?;
                if result != "ok" || self.running.journal.output()? != output {
                    return Err(invalid_reply("android_screenshot"));
                }
                let bytes = tokio::task::spawn_blocking(move || {
                    let data = storage::read(&path, 32 * 1024 * 1024);
                    DaemonSecureFile::remove_if_present(&path).map_err(|_| cleanup_required())?;
                    data
                })
                .await
                .map_err(|_| disconnected())??;
                if self.display(channel).await? != display {
                    return Err(surface::stale_observation());
                }
                Ok((bytes, display.geometry))
            })
            .await?;
        screenshot(bytes, geometry, None).await
    }

    async fn tap(&self, surface: &Surface, point: NormalizedPoint) -> TrailResult<()> {
        self.exchange(async |channel| {
            let display = self.display(channel).await?;
            if display.geometry != surface.observation.geometry || surface::revision(channel).await? != surface.revision
            {
                return Err(surface::stale_input());
            }
            let (x, y) = display.pixels(point);
            channel.tap(x, y).await
        })
        .await
    }

    async fn discard(&self) -> TrailResult<()> {
        let mut slot = self.channel.lock().await;
        drop(slot.take());
        self.running.discard().await
    }
}

#[cfg(test)]
mod instance_tests;
