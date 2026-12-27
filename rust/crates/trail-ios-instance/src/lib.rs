//! An iOS app instance is driven through a verified, separately supplied CLI package.
mod channel;
mod lifecycle;
mod surface;

use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailErrorCode, TrailResult};
use trail_host::DaemonSecureFile;
use trail_instance::{
    InstanceControl, InstanceEngine, OpenedInstance, Surface, cleanup_required, disconnected, invalid_reply,
    screenshot, unavailable, uncertain,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{NormalizedPoint, ScreenGeometry};

use channel::{Bridge, Engine, Reply, Target, VERSION};
use lifecycle::{Journal, Lease, Record};

static LOG: Logger = Logger::new(Area::Runtime, "ios-instance");

pub struct IosInstanceEngine {
    engine: Engine,
    file: PathBuf,
    clock: SharedClock,
}

impl IosInstanceEngine {
    pub fn new(directory: PathBuf, clock: SharedClock) -> Self {
        let binary = std::env::var_os("TRAIL_APPSIM").map(PathBuf::from).unwrap_or_default();
        let manifest = std::env::var("TRAIL_APPSIM_SHA256").unwrap_or_default();
        Self {
            engine: Engine { binary, manifest, root: directory.join("state") },
            file: directory.join("owner.json"),
            clock,
        }
    }

    async fn connect(&self, journal: &Journal, path: &Path, cancel: CancellationToken) -> TrailResult<OpenedInstance> {
        let target = lifecycle::launch(&self.engine, journal, path, &cancel).await?;
        let lease = Lease { engine: self.engine.clone(), target, journal: journal.clone(), clock: self.clock.clone() };
        lease.wait_ready(&cancel).await?;
        let driver = lease.driver().await?;
        let (bridge, hello) = negotiate(&lease, &driver).await?;
        if cancel.is_cancelled() {
            return Err(lifecycle::cancelled());
        }
        let ended = CancellationToken::new();
        let watcher = tokio::spawn(lease.clone().watch(ended.clone()));
        let application_id = journal.record().bundle;
        let control = Control {
            inner: Arc::new(Inner {
                lease,
                driver,
                app: application_id.clone(),
                bridge: Mutex::new(Some(bridge)),
                ended,
                watcher: Mutex::new(Some(watcher)),
                hello,
            }),
        };
        Ok(OpenedInstance {
            application_id,
            engine: "appsim".into(),
            version: VERSION.into(),
            control: Arc::new(control),
        })
    }
}

#[async_trait]
impl InstanceEngine for IosInstanceEngine {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosInstance
    }

    async fn recover(&self) -> TrailResult<()> {
        if !self.file.try_exists().map_err(|_| cleanup_required())? {
            return Ok(());
        }
        self.engine.verify().await?;
        if let Some(journal) = Journal::read(self.file.clone())? {
            lifecycle::recover(&self.engine, journal, self.clock.clone()).await?;
        }
        Ok(())
    }

    async fn open(&self, path: &Path, id: &DeviceId, cancel: CancellationToken) -> TrailResult<OpenedInstance> {
        self.engine.verify().await?;
        if !path.symlink_metadata().is_ok_and(|m| m.is_dir()) {
            return Err(trail_base::TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Select a local iOS Simulator .app directory.",
            ));
        }
        let directory = self.file.parent().ok_or_else(cleanup_required)?;
        DaemonSecureFile::prepare_directory(directory).map_err(|_| cleanup_required())?;
        if Journal::read(self.file.clone())?.is_some() {
            return Err(cleanup_required());
        }
        let journal = lifecycle::prepare(&self.engine, path, id, self.file.clone()).await?;
        match self.connect(&journal, path, cancel).await {
            Ok(opened) => Ok(opened),
            Err(error) => {
                LOG.debug("Rolling back an app launch", &[("error.code", LogValue::public(error.code))]);
                lifecycle::recover(&self.engine, journal, self.clock.clone()).await?;
                Err(error)
            }
        }
    }
}

fn validate_hello(hello: &Value, target: &Target, build: &str, bundle: &str) -> TrailResult<()> {
    if hello["engine"] != "appsim"
        || hello["protocol"] != 2
        || hello["version"] != VERSION
        || !target.matches(hello)
        || hello["build"] != build
        || hello["bundle"] != bundle
        || hello["can_drive"] != true
        || hello["offline"] != true
        || !hello["fidelity"].is_object()
    {
        return Err(invalid_reply("control_handshake"));
    }
    let commands = hello["commands"].as_array().ok_or_else(|| invalid_reply("control_commands"))?;
    if !["tree", "geometry", "touch", "shot"].iter().all(|name| commands.iter().any(|v| v == name)) {
        return Err(unavailable("instance_command"));
    }
    Ok(())
}

async fn negotiate(lease: &Lease, driver: &str) -> TrailResult<(Bridge, Value)> {
    let mut bridge = lease.engine.spawn("control")?;
    let hello = bridge.control(driver, &lease.target, "hello", "", json!({})).await?.value;
    let Record { build, bundle, .. } = lease.journal.record();
    validate_hello(&hello, &lease.target, &build, &bundle)?;
    Ok((bridge, hello))
}

struct Inner {
    lease: Lease,
    driver: String,
    app: String,
    bridge: Mutex<Option<Bridge>>,
    ended: CancellationToken,
    watcher: Mutex<Option<JoinHandle<()>>>,
    hello: Value,
}

impl Inner {
    async fn exchange(&self, cmd: &str, ticket: &str, args: Value) -> TrailResult<Reply> {
        let mut slot = self.bridge.lock().await;
        if self.ended.is_cancelled() {
            return Err(disconnected());
        }
        // Taking the bridge makes dropping this future a hard framing boundary.
        let mut bridge = match slot.take() {
            Some(bridge) => bridge,
            None => negotiate(&self.lease, &self.driver).await?.0,
        };
        let result = bridge.control(&self.driver, &self.lease.target, cmd, ticket, args).await?;
        *slot = Some(bridge);
        Ok(result)
    }

    async fn touch(&self, args: Value) -> TrailResult<()> {
        let lease = &self.lease;
        let ticket = lease.engine.reserve(&self.driver).await?;
        lease.journal.save_action(ticket.clone())?;
        let receipt = match self.exchange("touch", &ticket, args).await {
            Ok(reply) => reply.value,
            Err(error)
                if matches!(
                    error.code,
                    TrailErrorCode::TargetNotActionable | TrailErrorCode::CapabilityUnavailable
                ) =>
            {
                return Err(error);
            }
            Err(error) => {
                LOG.debug("Resolving a missing touch reply", &[("error.code", LogValue::public(error.code))]);
                lifecycle::resolve_ticket(&lease.engine, &self.driver, &lease.target, &ticket).await?
            }
        };
        if receipt["dispatched"] != true || !receipt["sequence"].is_u64() {
            return Err(uncertain());
        }
        Ok(())
    }
}

struct Control {
    inner: Arc<Inner>,
}

#[async_trait]
impl InstanceControl for Control {
    fn ended(&self) -> CancellationToken {
        self.inner.ended.clone()
    }

    async fn geometry(&self) -> TrailResult<ScreenGeometry> {
        let reply = self.inner.exchange("geometry", "", json!({})).await?;
        surface::geometry(&reply.value, None).map(|(geometry, _)| geometry)
    }

    async fn tree(&self) -> TrailResult<Surface> {
        let reply = self.inner.exchange("tree", "", json!({})).await?;
        surface::tree(&self.inner.app, reply.value)
    }

    async fn screenshot(&self) -> TrailResult<trail_instance::VerifiedCapture> {
        let scale: u8 =
            if self.inner.hello["capture_scales"].as_array().is_some_and(|a| a.iter().any(|v| v == 2)) { 2 } else { 1 };
        let reply = self.inner.exchange("shot", "", json!({"scale":scale})).await?;
        if reply.value["scale"] != scale {
            return Err(invalid_reply("capture_scale"));
        }
        let (geometry, _) = surface::geometry(&reply.value, Some(scale))?;
        screenshot(reply.png, geometry, reply.value["sha256"].as_str()).await
    }

    async fn tap(&self, surface: &Surface, point: NormalizedPoint) -> TrailResult<()> {
        let viewport = surface.observation.geometry.viewport_in_screen_points;
        let args = json!({"revision":surface.revision,
            "x":(point.x*viewport.width).min(viewport.width.next_down()),
            "y":(point.y*viewport.height).min(viewport.height.next_down())});
        let inner = self.inner.clone();
        tokio::spawn(async move { inner.touch(args).await }).await.map_err(|_| uncertain())?
    }

    async fn discard(&self) -> TrailResult<()> {
        self.inner.ended.cancel();
        if let Some(task) = self.inner.watcher.lock().await.take() {
            task.await.map_err(|_| cleanup_required())?;
        }
        if let Some(bridge) = self.inner.bridge.lock().await.take()
            && let Err(error) = bridge.finish().await
        {
            LOG.debug("Control closed before disposal", &[("error.code", LogValue::public(error.code))]);
        }
        self.inner.lease.close().await
    }
}

#[cfg(test)]
mod instance_tests;
