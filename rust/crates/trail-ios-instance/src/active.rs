//! The app home outlives an individual process. Swap its driver and video source
//! under the same exclusive lock. A late operation still holds the retired generation.
use crate::{Bridge, Inner, LOG, Lease, gestures, lifecycle, negotiate, simulation, video};
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Weak},
};
use tokio::sync::{Mutex, RwLock};
use tokio_util::sync::CancellationToken;
use trail_base::TrailResult;
use trail_instance::{Drawing, LaunchOptions, cleanup_required, disconnected, invalid_reply, uncertain};
use trail_logging::LogValue;

pub(super) struct Active {
    pub current: RwLock<Arc<Inner>>,
    pub capabilities: Value,
    pub inspect_data: bool,
    pub ended: CancellationToken,
    pub display: crate::status::Display,
    pub location: Mutex<simulation::DeviceLocation>,
    pub camera: Mutex<simulation::CameraChoice>,
    pub microphone: Mutex<trail_instance::microphone::Input>,
    path: PathBuf,
    options: LaunchOptions,
}

fn generation(
    lease: Lease,
    driver: String,
    bridge: Bridge,
    hello: Value,
    instance: &CancellationToken,
    display: crate::status::Display,
) -> Arc<Inner> {
    let ended = instance.child_token();
    let watcher = tokio::spawn(lease.clone().watch(ended.clone(), instance.clone()));
    let can_pace = hello["commands"].as_array().is_some_and(|all| all.iter().any(|name| name == "app_rate"));
    let inner = Arc::new_cyclic(|inner: &Weak<Inner>| Inner {
        app: lease.journal.record().bundle,
        lease,
        driver,
        hello,
        ended,
        display,
        bridge: Mutex::new(Some(bridge)),
        cpu: Mutex::default(),
        action: Mutex::new(()),
        pointer: Mutex::new(None),
        watcher: Mutex::new(Some(watcher)),
        drawing: can_pace.then(|| drawing(inner.clone())),
    });
    // A relaunched app keeps the last rate. Its next viewer asks again.
    if let Some(drawing) = &inner.drawing {
        drawing.request(Drawing::UNWATCHED);
    }
    tokio::spawn(read_early(Arc::downgrade(&inner)));
    inner
}

/// An app first read well after it draws never publishes the identifiers of its tab bar. Reading it
/// as it starts keeps them, whenever the first client looks.
async fn read_early(inner: Weak<Inner>) {
    let Some(inner) = inner.upgrade() else { return };
    if let Err(error) = inner.inspection(None).await {
        LOG.debug("The early read of an app instance failed", &[("error.code", LogValue::public(error.code))]);
    }
}

fn drawing(inner: Weak<Inner>) -> Arc<Drawing> {
    Drawing::new(None, move |rate| {
        let inner = inner.upgrade();
        Box::pin(async move {
            let inner = inner.ok_or_else(disconnected)?;
            let reply = inner.exchange("app_rate", "", json!({"fps":rate})).await?;
            if reply.value["fps"] != rate {
                return Err(invalid_reply("ios_drawing_rate"));
            }
            Ok(())
        })
    })
}

impl Active {
    pub fn start(
        lease: Lease,
        driver: String,
        bridge: Bridge,
        capabilities: Value,
        path: &Path,
        options: LaunchOptions,
        inspect_data: bool,
    ) -> Arc<Self> {
        let ended = CancellationToken::new();
        let display = crate::status::Display::new(&capabilities);
        let current = generation(lease, driver, bridge, capabilities.clone(), &ended, display.clone());
        let run = Arc::new(Self {
            current: RwLock::new(current),
            location: Mutex::default(),
            camera: Mutex::default(),
            microphone: Mutex::default(),
            capabilities,
            inspect_data,
            ended,
            path: path.to_owned(),
            options,
            display,
        });
        run.display.follow(&run);
        run
    }

    pub fn supports(&self, command: &str) -> bool {
        self.capabilities["commands"].as_array().is_some_and(|commands| commands.iter().any(|name| name == command))
    }

    pub async fn reopen(self: &Arc<Self>, language: Option<String>) -> TrailResult<()> {
        // Cancellation of an HTTP request must not abandon a stopped app halfway
        // through the handover, nor cause a second dispatch on reconnection.
        let run = self.clone();
        tokio::spawn(async move {
            let mut current = run.current.write().await;
            if run.ended.is_cancelled() {
                return Err(disconnected());
            }
            current.lease.validate_build(&run.path).await?;
            let environment = simulation::Environment::capture(&current, *run.location.lock().await).await?;
            match run.replacement(&current, language.as_deref()).await {
                Ok(next) => {
                    *current = next;
                    // A failed restoration must leave a live, owned app, so the
                    // caller can inspect it without replaying the relaunch.
                    let restored = async {
                        environment.restore(&current).await?;
                        simulation::restore_media(&run, &current).await
                    }
                    .await;
                    run.display.request();
                    restored
                }
                Err(error) => {
                    run.ended.cancel();
                    Err(error)
                }
            }
        })
        .await
        .map_err(|_| uncertain())?
    }

    async fn replacement(&self, old: &Inner, language: Option<&str>) -> TrailResult<Arc<Inner>> {
        old.drain().await?;
        let lease = old.lease.relaunch(&self.path, self.options, language, &old.hello, self.inspect_data).await?;
        let inspect_data = lease.wait_ready(self.options, &self.ended).await?;
        let driver = lease.driver().await?;
        let (bridge, hello) = negotiate(&lease, &driver).await?;
        lifecycle::check_launch_policy(&hello, self.options)?;
        crate::inspection::metro::check(&hello, self.options.metro)?;
        if language.is_some_and(|value| hello["language"] != value)
            || inspect_data != self.inspect_data
            || gestures::features(&old.hello) != gestures::features(&hello)
            || simulation::features(&old.hello) != simulation::features(&hello)
            || video::scale(&old.hello) != video::scale(&hello)
            || crate::audio::available(&old.hello) != crate::audio::available(&hello)
        {
            return Err(invalid_reply("relaunch_capabilities"));
        }
        Ok(generation(lease, driver, bridge, hello, &self.ended, self.display.clone()))
    }

    pub async fn discard(&self) -> TrailResult<()> {
        self.ended.cancel();
        let current = self.current.write().await;
        current.drain().await?;
        let lease = &current.lease;
        // An interrupted transition can leave the journal ahead of the live handle.
        lifecycle::recover(&lease.engine, lease.journal.clone(), lease.clock.clone()).await
    }
}

impl Inner {
    async fn drain(&self) -> TrailResult<()> {
        self.ended.cancel();
        let _action = self.action.lock().await;
        drop(self.pointer.lock().await.take());
        if let Some(task) = self.watcher.lock().await.take() {
            task.await.map_err(|_| cleanup_required())?;
        }
        if let Some(bridge) = self.bridge.lock().await.take()
            && let Err(error) = bridge.finish().await
        {
            LOG.debug("App control stream closed before release", &[("error.code", LogValue::public(error.code))]);
        }
        Ok(())
    }
}

#[cfg(all(test, unix))]
mod instance_tests {
    use super::*;
    use crate::{
        channel::{Engine, Target},
        lifecycle::Journal,
    };
    use std::{os::unix::fs::PermissionsExt, time::Duration};
    use trail_host::DaemonSecureFile;

    /// An engine that writes down what it is asked and never answers.
    fn engine(folder: &Path) -> Engine {
        let binary = folder.join("appsim");
        std::fs::write(&binary, "#!/bin/sh\nwhile read -r line; do echo \"$line\" >> \"$0.log\"; done\n").unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
        Engine { binary, root: folder.join("root"), manifest: "a".repeat(64) }
    }

    #[tokio::test]
    async fn a_started_app_is_read_before_any_client_asks() {
        let folder = tempfile::tempdir().unwrap();
        let name = "c".repeat(32);
        let owner = folder.path().join(format!("owner-{name}.json"));
        let record = json!({"owner":"a".repeat(64),"launch":"b".repeat(32),"name":name,"bundle":"com.example.app",
            "build":"d".repeat(64),"target":null,"renew":null,"driver":null,"action":null,"dispose":null});
        DaemonSecureFile::write_atomically(record.to_string().as_bytes(), &owner).unwrap();
        let engine = engine(folder.path());
        let log = folder.path().join("appsim.log");
        let bridge = engine.spawn("control").unwrap();
        let lease = Lease {
            engine,
            target: Target { instance: "e".repeat(32), generation: "f".repeat(32) },
            journal: Journal::read(owner).unwrap().unwrap(),
            clock: Arc::new(trail_base::ContinuousRuntimeClock),
        };
        let hello = json!({"commands":[]});
        let display = crate::status::Display::new(&hello);
        let _app = generation(lease, "a".repeat(64), bridge, hello, &CancellationToken::new(), display);
        let asked = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                match std::fs::read_to_string(&log) {
                    Ok(text) if text.ends_with('\n') => break text,
                    _ => tokio::time::sleep(Duration::from_millis(5)).await,
                }
            }
        })
        .await
        .expect("the app was never read");
        assert_eq!(serde_json::from_str::<Value>(&asked).unwrap()["cmd"], "tree");
    }
}
