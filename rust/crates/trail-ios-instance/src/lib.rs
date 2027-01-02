//! An iOS app instance is driven through a verified, separately supplied CLI package.

#![cfg(unix)]

mod active;
mod audio;
mod channel;
mod gestures;
mod handoff;
mod input;
mod inspection;
mod lifecycle;
#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
mod setup;
mod simulation;
mod status;
mod surface;
mod video;
use active::Active;

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailErrorCode, TrailResult};
use trail_host::DaemonSecureFile;
use trail_instance::{
    Drawing, InstanceControl, InstanceEngine, OpenedInstance, Surface, cleanup_required, disconnected, invalid_reply,
    screenshot, unavailable, uncertain,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{NormalizedPoint, ScreenGeometry};

use channel::{Bridge, Engine, Reply, Target, VERSION};
use lifecycle::{Journal, Lease, Record};

static LOG: Logger = Logger::new(Area::Runtime, "ios-instance");

pub struct IosInstanceEngine {
    engine: Engine,
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    managed: Option<trail_instance::packages::EnginePackage>,
    directory: PathBuf,
    clock: SharedClock,
    /// Apps a lost daemon left that only an installed engine can close. The next open retries them.
    abandoned: Mutex<Vec<PathBuf>>,
}

impl IosInstanceEngine {
    pub fn new(directory: PathBuf, clock: SharedClock) -> Self {
        let engine = Engine {
            binary: std::env::var_os("TRAIL_APPSIM").map(PathBuf::from).unwrap_or_default(),
            manifest: std::env::var("TRAIL_APPSIM_SHA256").unwrap_or_default(),
            root: directory.join("state"),
        };
        Self {
            engine,
            #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
            managed: None,
            directory,
            clock,
            abandoned: Mutex::default(),
        }
    }

    /// Closes what the start could not, now that the engine is here. Each record gets one more try.
    async fn recover_abandoned(&self) {
        let abandoned = std::mem::take(&mut *self.abandoned.lock().await);
        for file in abandoned {
            let recovered = async {
                match Journal::read(file)? {
                    Some(journal) => lifecycle::recover(&self.engine, journal, self.clock.clone()).await,
                    None => Ok(()),
                }
            };
            if let Err(error) = recovered.await {
                LOG.debug("Could not close an abandoned iOS app", &[("error.code", LogValue::public(error.code))]);
            }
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

    async fn connect(
        &self,
        journal: &Journal,
        path: &Path,
        id: &DeviceId,
        options: trail_instance::LaunchOptions,
        usage: Option<tokio::sync::OwnedRwLockReadGuard<()>>,
        cancel: CancellationToken,
    ) -> TrailResult<OpenedInstance> {
        let target = lifecycle::launch(&self.engine, journal, path, options, &cancel).await?;
        let lease = Lease { engine: self.engine.clone(), target, journal: journal.clone(), clock: self.clock.clone() };
        let inspect_data = lease.wait_ready(options, &cancel).await?;
        let driver = lease.driver().await?;
        let (bridge, hello) = negotiate(&lease, &driver).await?;
        lifecycle::check_launch_policy(&hello, options)?;
        inspection::metro::check(&hello, options.metro)?;
        if cancel.is_cancelled() {
            return Err(lifecycle::cancelled());
        }
        let application_id = journal.record().bundle;
        let control = Control {
            _usage: usage,
            application: presentation(path, id, &application_id).await,
            run: Active::start(lease, driver, bridge, hello, path, options, inspect_data),
        };
        Ok(OpenedInstance {
            application_id,
            engine: "appsim".into(),
            version: VERSION.into(),
            // `validate_hello` accepts nothing else.
            offline: true,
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
        handoff::sweep(&self.directory);
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        if let Some(package) = &self.managed {
            package.sweep().await;
        }
        trail_instance::recover_owners(&self.directory, |file| async move {
            if let Some(journal) = Journal::read(file.clone())? {
                if let Err(error) = self.engine.verify().await {
                    self.abandoned.lock().await.push(file);
                    return Err(error);
                }
                lifecycle::recover(&self.engine, journal, self.clock.clone()).await?;
            }
            Ok(())
        })
        .await
    }

    async fn open(
        &self,
        path: &Path,
        id: &DeviceId,
        options: trail_instance::LaunchOptions,
        cancel: CancellationToken,
    ) -> TrailResult<OpenedInstance> {
        if options.offline == Some(false) {
            return Err(trail_instance::offline_only("iOS app instances always run without internet."));
        }
        let usage = self.lease().await;
        self.engine.verify().await?;
        self.recover_abandoned().await;
        if !path.symlink_metadata().is_ok_and(|m| m.is_dir())
            || !path.join("Info.plist").symlink_metadata().is_ok_and(|m| m.is_file())
        {
            return Err(trail_base::TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Select a local iOS Simulator .app directory containing Info.plist.",
            ));
        }
        let file = trail_instance::owner_file(&self.directory, id)?;
        DaemonSecureFile::prepare_directory(&self.directory).map_err(|_| cleanup_required())?;
        if Journal::read(file.clone())?.is_some() {
            return Err(cleanup_required());
        }
        let journal = lifecycle::prepare(&self.engine, path, id, file).await?;
        match self.connect(&journal, path, id, options, usage, cancel).await {
            Ok(opened) => Ok(opened),
            Err(error) => {
                LOG.debug("Rolling back an app launch", &[("error.code", LogValue::public(error.code))]);
                let rollback = lifecycle::recover(&self.engine, journal, self.clock.clone()).await;
                Err(trail_instance::rolled_back(error, rollback))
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
    cpu: Mutex<trail_instance::CpuTime>,
    // A detached input can outlive a cancelled caller. Drain it before retiring its journal.
    action: Mutex<()>,
    pointer: Mutex<Option<input::Pointer>>,
    ended: CancellationToken,
    watcher: Mutex<Option<JoinHandle<()>>>,
    hello: Value,
    display: status::Display,
    /// `None`: this engine has no drawing rate.
    drawing: Option<Arc<Drawing>>,
}

// Only observations can start over on a new control channel. Ticketed commands must
// reconcile with the journal even when a disconnect happened during the write.
fn can_repeat_read(cmd: &str, ticket: &str, error: &trail_base::TrailError) -> bool {
    ticket.is_empty()
        && error.detail_value("reason") == Some("instance_disconnected")
        && matches!(
            cmd,
            "tree"
                | "hit_test"
                | "geometry"
                | "lifecycle"
                | "regional_clock"
                | "shot"
                | "announcements"
                | "camera"
                | "microphone"
                | "diagnostics"
                | "metro"
                | "diagnostic_logs"
                | "network_flows"
                | "network_flow"
        )
}

impl Inner {
    async fn focus_at(self: &Arc<Self>, surface: &Surface, point: NormalizedPoint) -> TrailResult<()> {
        let viewport = surface.observation.geometry.viewport_in_screen_points;
        let args = json!({"revision":surface.revision,
            "x":(point.x*viewport.width).min(viewport.width.next_down()),
            "y":(point.y*viewport.height).min(viewport.height.next_down())});
        self.mutate("touch", args).await
    }

    async fn inspection(&self, point: Option<NormalizedPoint>) -> TrailResult<(surface::Tree, Option<usize>)> {
        let mut args = json!({});
        if self.hello["supports_tree_containers"] == true {
            args["containers"] = true.into();
        }
        let command = if let Some(point) = point {
            let reply = self.exchange("geometry", "", json!({})).await?;
            let (geometry, revision) = surface::geometry(&reply.value, None)?;
            let bounds = geometry.viewport_in_screen_points;
            args["x"] = (point.x * bounds.width).min(bounds.width.next_down()).into();
            args["y"] = (point.y * bounds.height).min(bounds.height.next_down()).into();
            args["revision"] = revision.into();
            "hit_test"
        } else {
            "tree"
        };
        let reply = self.exchange(command, "", args).await?;
        let hit = if point.is_some() { surface::hit(&reply.value)? } else { None };
        Ok((surface::observation(reply.value)?, hit))
    }

    // UIKit can publish a scene orientation before resizing its window. Only repeat
    // coordinate-free observations. Never resend an input, a ticket or a hit test.
    async fn observe_on(&self, bridge: &mut Bridge, cmd: &str, args: &Value) -> TrailResult<Reply> {
        let clock = &self.lease.clock;
        let deadline = trail_base::monotonic_deadline(Duration::from_secs(1), clock.now());
        loop {
            let reply = bridge.control(&self.driver, &self.lease.target, cmd, "", args.clone()).await?;
            if !matches!(cmd, "geometry" | "tree" | "shot") || !surface::between_layouts(&reply.value) {
                return Ok(reply);
            }
            if clock.now() >= deadline {
                return Err(uncertain().detail("phase", "rotation_layout"));
            }
            tokio::select! {
                _ = self.ended.cancelled() => return Err(disconnected()),
                _ = clock.sleep_for(Duration::from_millis(20)) => {}
            }
        }
    }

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
        let result = if ticket.is_empty() {
            match self.observe_on(&mut bridge, cmd, &args).await {
                Err(error) if can_repeat_read(cmd, ticket, &error) && !self.ended.is_cancelled() => {
                    LOG.debug(
                        "Reconnecting the app observation channel",
                        &[("error.code", LogValue::public(error.code))],
                    );
                    drop(bridge);
                    bridge = negotiate(&self.lease, &self.driver).await?.0;
                    self.observe_on(&mut bridge, cmd, &args).await?
                }
                reply => reply?,
            }
        } else {
            bridge.control(&self.driver, &self.lease.target, cmd, ticket, args).await?
        };
        *slot = Some(bridge);
        if cmd == "geometry" && !self.ended.is_cancelled() {
            self.display.update(&result.value);
        }
        Ok(result)
    }

    async fn dispatch(&self, cmd: &str, args: Value) -> TrailResult<()> {
        let _action = self.action.lock().await;
        if self.ended.is_cancelled() {
            return Err(disconnected());
        }
        let lease = &self.lease;
        let ticket = lease.engine.reserve(&self.driver).await?;
        lease.journal.save_action(ticket.clone())?;
        let receipt = match self.exchange(cmd, &ticket, args).await {
            Ok(reply) => reply.value,
            Err(error)
                if matches!(
                    error.code,
                    TrailErrorCode::TargetNotActionable
                        | TrailErrorCode::CapabilityUnavailable
                        | TrailErrorCode::InvalidArgument
                ) =>
            {
                return Err(error);
            }
            Err(error) => {
                LOG.debug("Resolving a missing input receipt", &[("error.code", LogValue::public(error.code))]);
                lifecycle::resolve_ticket(&lease.engine, &self.driver, &lease.target, &ticket).await?
            }
        };
        if receipt["dispatched"] != true || !receipt["sequence"].is_u64() {
            return Err(uncertain());
        }
        if cmd == "set_regional_clock" || cmd == "rotate" || cmd == "appearance" {
            self.display.request();
        }
        Ok(())
    }
}

#[cfg(target_os = "macos")]
async fn presentation(path: &Path, id: &DeviceId, app: &str) -> trail_instance::InstanceApplication {
    let (path, id, app) = (path.to_owned(), id.clone(), app.to_owned());
    match tokio::task::spawn_blocking(move || trail_ios_applications::bundle_presentation(&id, &path, &app)).await {
        Ok(Ok((details, icon))) => return trail_instance::InstanceApplication::from_build(details, Some(icon)),
        Ok(Err(error)) => LOG.debug("Could not read app artwork", &[("error.code", LogValue::public(error.code))]),
        Err(error) => LOG.debug("App artwork task stopped", &[("error.type", LogValue::error_type(&error))]),
    }
    trail_instance::InstanceApplication::default()
}

#[cfg(not(target_os = "macos"))]
async fn presentation(_: &Path, _: &DeviceId, _: &str) -> trail_instance::InstanceApplication {
    trail_instance::InstanceApplication::default()
}

struct Control {
    _usage: Option<tokio::sync::OwnedRwLockReadGuard<()>>,
    application: trail_instance::InstanceApplication,
    run: Arc<Active>,
}

#[async_trait]
impl InstanceControl for Control {
    fn application(&self) -> Option<&trail_instance::InstanceApplication> {
        Some(&self.application)
    }

    fn ended(&self) -> CancellationToken {
        self.run.ended.clone()
    }

    fn status_bar(&self) -> Option<tokio::sync::watch::Receiver<Option<trail_instance::StatusBar>>> {
        self.run.display.subscribe()
    }

    fn inspection(&self) -> Option<&dyn trail_instance::Inspection> {
        Some(self)
    }

    fn simulation(&self) -> Option<&dyn trail_instance::Simulation> {
        Some(self)
    }

    fn features(&self) -> Vec<trail_instance::Feature> {
        let mut features = gestures::features(&self.run.capabilities);
        features.extend(simulation::features(&self.run.capabilities));
        if self.run.inspect_data {
            features.push(trail_instance::Feature::AppData);
        }
        if inspection::metro::enabled(&self.run.capabilities) {
            features.push(trail_instance::Feature::Metro);
        }
        features.push(trail_instance::Feature::Relaunch);
        features
    }

    async fn gesture(self: Arc<Self>, surface: Surface, gesture: trail_instance::Gesture) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        inner.gesture(&surface, gesture).await
    }

    fn validate_text(&self, text: &str, replace: bool) -> TrailResult<()> {
        gestures::validate_text(text, replace)
    }

    async fn edit_at(&self, surface: &Surface, point: NormalizedPoint, text: &str, replace: bool) -> TrailResult<()> {
        // Keep the same app generation from the focus tap through the edit.
        let inner = self.run.current.read().await;
        inner.focus_at(surface, point).await?;
        inner.edit(text, replace).await
    }

    async fn rotate(&self, axis: trail_instance::Axis) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        inner.rotate(axis).await
    }

    async fn open_url(&self, url: &str) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        inner.mutate("open", json!({"url":url})).await
    }

    async fn relaunch(&self) -> TrailResult<()> {
        self.run.reopen(None).await
    }

    async fn activate(&self) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        inner.mutate("app_state", json!({"value":"foreground"})).await
    }

    async fn front(&self) -> TrailResult<trail_runtime::ApplicationSurface> {
        let inner = self.run.current.read().await;
        let state = inner.exchange("lifecycle", "", json!({})).await?.value;
        surface::front(&state, &inner.app)
    }

    fn supports_pointer(&self) -> bool {
        self.run.supports("pointer")
    }
    fn supports_typing(&self) -> bool {
        self.run.supports("type")
    }

    async fn pointer(&self, event: trail_runtime::InteractivePointerEvent) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        if !self.supports_pointer() {
            return Err(unavailable("instance_pointer"));
        }
        let inner = inner.clone();
        tokio::spawn(async move { inner.pointer(event).await }).await.map_err(|_| uncertain())?
    }

    async fn type_focused(&self, text: &str) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        inner.edit(text, false).await
    }

    fn supports_audio(&self) -> bool {
        audio::available(&self.run.capabilities)
    }

    async fn audio(&self) -> TrailResult<Box<dyn trail_instance::audio::Source>> {
        audio::open(self.run.clone()).await
    }

    fn supports_video(&self) -> bool {
        video::scale(&self.run.capabilities).is_some()
    }

    async fn video(&self) -> TrailResult<Box<dyn trail_instance::Video>> {
        let inner = self.run.current.read().await;
        video::open(inner.clone()).await
    }

    async fn geometry(&self) -> TrailResult<ScreenGeometry> {
        let inner = self.run.current.read().await;
        let reply = inner.exchange("geometry", "", json!({})).await?;
        surface::geometry(&reply.value, None).map(|(geometry, _)| geometry)
    }

    async fn tree(&self) -> TrailResult<Surface> {
        let inner = self.run.current.read().await;
        let (tree, _) = inner.inspection(None).await?;
        surface::project(&inner.app, tree)
    }

    async fn inspect(&self, point: Option<NormalizedPoint>) -> TrailResult<(Surface, Option<usize>)> {
        let inner = self.run.current.read().await;
        let (tree, hit) = inner.inspection(point).await?;
        // The public tree inserts an application root before the first engine node.
        Ok((surface::project(&inner.app, tree)?, hit.map(|index| index + 1)))
    }

    async fn screenshot(&self) -> TrailResult<trail_instance::VerifiedCapture> {
        let inner = self.run.current.read().await;
        let scale: u8 =
            if inner.hello["capture_scales"].as_array().is_some_and(|a| a.iter().any(|v| v == 2)) { 2 } else { 1 };
        let reply = inner.exchange("shot", "", json!({"scale":scale})).await?;
        if reply.value["scale"] != scale {
            return Err(invalid_reply("capture_scale"));
        }
        let (geometry, _) = surface::geometry(&reply.value, Some(scale))?;
        screenshot(reply.png, geometry, reply.value["sha256"].as_str()).await
    }

    async fn tap(&self, surface: &Surface, point: NormalizedPoint) -> TrailResult<()> {
        self.run.current.read().await.focus_at(surface, point).await
    }

    async fn discard(&self) -> TrailResult<()> {
        self.run.discard().await
    }
}

#[cfg(test)]
mod instance_tests;
