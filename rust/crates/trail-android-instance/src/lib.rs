//! A local, offline Android app Session backed by a separately installed runtime.
mod channel;
mod input;
mod lifecycle;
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
use storage::{Journal, Package, VERSION};

static LOG: Logger = Logger::new(Area::Runtime, "android-instance");

pub struct AndroidInstanceEngine {
    package: Package,
    directory: PathBuf,
    clock: SharedClock,
}

impl AndroidInstanceEngine {
    pub fn new(directory: PathBuf, clock: SharedClock) -> Self {
        Self { package: Package::configured(), directory, clock }
    }
}

#[async_trait]
impl InstanceEngine for AndroidInstanceEngine {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidInstance
    }

    async fn recover(&self) -> TrailResult<()> {
        trail_instance::recover_owners(&self.directory, |file| lifecycle::recover(file, self.clock.clone())).await
    }

    async fn open(&self, build: &Path, id: &DeviceId, cancel: CancellationToken) -> TrailResult<OpenedInstance> {
        let engine = self.package.clone();
        let file = trail_instance::owner_file(&self.directory, id)?;
        let recovery = file.clone();
        let name = id.native_identifier().to_owned();
        let apk = build.to_owned();
        let (journal, app, application) = tokio::task::spawn_blocking(move || {
            engine.verify()?;
            Journal::prepare(file, name, &apk)
        })
        .await
        .map_err(|_| cleanup_required())??;
        if cancel.is_cancelled() {
            lifecycle::clear(journal).await?;
            return Err(lifecycle::cancelled());
        }
        let running = match Running::launch(&self.package, journal).await {
            Ok(running) => running,
            Err(error) => {
                LOG.debug("Rolling back Android startup", &[("error.code", LogValue::public(error.code))]);
                lifecycle::recover(recovery, self.clock.clone()).await?;
                return Err(error);
            }
        };
        let start = async {
            let (port, mut channel) = running.ready(self.clock.clone(), &cancel).await?;
            channel.screen().await?;
            surface::revision(&mut channel).await?;
            if cancel.is_cancelled() {
                return Err(lifecycle::cancelled());
            }
            Ok((port, channel))
        }
        .await;
        match start {
            Ok((port, channel)) => Ok(OpenedInstance {
                application_id: app.clone(),
                engine: "apksim".into(),
                version: VERSION.into(),
                control: Arc::new(Control {
                    application,
                    running,
                    app,
                    port,
                    channel: Mutex::new(Some(channel)),
                    contact: Mutex::new(None),
                }),
            }),
            Err(error) => {
                LOG.debug("Rolling back Android admission", &[("error.code", LogValue::public(error.code))]);
                running.discard().await?;
                Err(error)
            }
        }
    }
}

struct Control {
    application: trail_instance::InstanceApplication,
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

    fn supports_video(&self) -> bool {
        true
    }

    async fn video(&self) -> TrailResult<Box<dyn trail_instance::Video>> {
        let mut channel = lifecycle::connect(&self.running.journal, self.port).await?;
        let geometry = self.display(&mut channel).await?.geometry;
        video::open(channel, geometry).await
    }

    async fn geometry(&self) -> TrailResult<ScreenGeometry> {
        self.exchange(async |channel| Ok(self.display(channel).await?.geometry)).await
    }

    async fn tree(&self) -> TrailResult<Surface> {
        self.exchange(async |channel| surface::observe(&self.app, channel).await).await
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
