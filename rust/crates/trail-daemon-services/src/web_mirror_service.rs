//! The mirror page the daemon serves to browsers on this computer: whether it is on, its port and
//! whether it answers. Off until a person asks; the choice and the port are kept in
//! `runtime/web-mirror/settings.json`.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{ChangeSignal, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};
use crate::state_errors::could_not_save;

static LOG: Logger = Logger::new(Area::Daemon, "web-mirror");

/// The reason detail of a listener that could not take its port.
pub const WEB_MIRROR_PORT_IN_USE_REASON: &str = "port_in_use";

/// Serves the page on this computer's loopback address.
#[async_trait]
pub trait WebMirrorListening: Send + Sync {
    /// Fails with [`WEB_MIRROR_PORT_IN_USE_REASON`] when another process holds the port.
    async fn start(&self, port: u16) -> TrailResult<()>;
    /// Ends every open page and frees the port.
    async fn stop(&self);
    fn is_listening(&self) -> bool;
}

/// A daemon that serves no page.
pub struct UnavailableWebMirrorListener;

#[async_trait]
impl WebMirrorListening for UnavailableWebMirrorListener {
    async fn start(&self, _port: u16) -> TrailResult<()> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "This daemon does not serve the web mirror."))
    }

    async fn stop(&self) {}

    fn is_listening(&self) -> bool {
        false
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebMirrorIssue {
    PortUnavailable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WebMirrorSnapshot {
    pub enabled: bool,
    pub listening: bool,
    pub port: u16,
}

impl WebMirrorSnapshot {
    /// Why the page does not answer while it is on.
    pub fn issue(&self) -> Option<WebMirrorIssue> {
        (self.enabled && !self.listening).then_some(WebMirrorIssue::PortUnavailable)
    }

    /// The page's address, while it answers.
    pub fn url(&self) -> Option<String> {
        self.listening.then(|| format!("http://127.0.0.1:{}/", self.port))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
struct Settings {
    enabled: bool,
    port: u16,
}

#[derive(Default)]
struct State {
    cached: Option<Settings>,
    /// Waits for the port another process held when the daemon started.
    waiting: Option<OwnedTask<()>>,
}

pub struct WebMirrorService {
    file: PathBuf,
    listener: Arc<dyn WebMirrorListening>,
    clock: SharedClock,
    state: Mutex<State>,
    signal: ChangeSignal<()>,
    /// Serializes turning on and off: each awaits the listener.
    transition: tokio::sync::Mutex<()>,
    me: Weak<WebMirrorService>,
}

impl WebMirrorService {
    /// Next to remote access (7411) and network sharing (7412).
    pub const DEFAULT_PORT: u16 = 7413;
    /// Ports tried from the kept one when a person turns the page on and another process holds it.
    pub const PORT_ATTEMPTS: u16 = 20;
    /// How often a restored page asks again for its port.
    pub const PORT_RETRY: Duration = Duration::from_secs(2);

    pub fn new(directory: &Path, listener: Arc<dyn WebMirrorListening>, clock: SharedClock) -> Arc<Self> {
        Arc::new_cyclic(|me| Self {
            file: directory.join("settings.json"),
            listener,
            clock,
            state: Mutex::default(),
            signal: ChangeSignal::new(),
            transition: tokio::sync::Mutex::new(()),
            me: me.clone(),
        })
    }

    /// Yields after each change (latest-only per observer).
    pub fn changes(&self) -> EventStream<()> {
        self.signal.changes(None)
    }

    pub fn snapshot(&self) -> WebMirrorSnapshot {
        let settings = self.settings();
        WebMirrorSnapshot {
            enabled: settings.enabled,
            listening: settings.enabled && self.listener.is_listening(),
            port: settings.port,
        }
    }

    /// Serves the page again when it was left on. On the same port, once it is free: open pages and
    /// bookmarks have it.
    pub async fn restore(&self) {
        let _serialized = self.transition.lock().await;
        let settings = self.settings();
        if !settings.enabled {
            return;
        }
        if let Err(error) = self.listener.start(settings.port).await {
            LOG.warning(
                "The web mirror could not be restored; waiting for its port",
                &[("port", LogValue::public(settings.port)), ("error.type", LogValue::error_type(&error))],
            );
            let (service, clock) = (self.me.clone(), self.clock.clone());
            self.state().waiting = Some(OwnedTask::spawn(async move {
                loop {
                    clock.sleep_for(Self::PORT_RETRY).await;
                    let Some(service) = service.upgrade() else { return };
                    let _serialized = service.transition.lock().await;
                    match service.listener.start(settings.port).await {
                        Ok(()) => {
                            service.signal.notify_all();
                            return;
                        }
                        Err(error) => LOG.debug(
                            "The web mirror is still waiting for its port",
                            &[("port", LogValue::public(settings.port)), ("error.type", LogValue::error_type(&error))],
                        ),
                    }
                }
            }));
        }
        self.signal.notify_all();
    }

    /// The daemon is going down; the person's choice stays.
    pub async fn stop_listening(&self) {
        let _serialized = self.transition.lock().await;
        self.state().waiting = None;
        self.listener.stop().await;
    }

    /// Runs to its end even when the request that asked for it goes away.
    pub async fn set_enabled(self: &Arc<Self>, enabled: bool) -> TrailResult<WebMirrorSnapshot> {
        let service = self.clone();
        trail_base::run_to_completion(async move {
            let _serialized = service.transition.lock().await;
            let applied = service.apply(enabled).await;
            // A failed request leaves the saved choice in force, including a pending retry.
            if applied.is_ok() {
                service.state().waiting = None;
            }
            service.signal.notify_all();
            applied?;
            Ok(service.snapshot())
        })
        .await
    }

    async fn apply(&self, enabled: bool) -> TrailResult<()> {
        let settings = self.settings();
        if !enabled {
            self.save(Settings { enabled: false, ..settings })?;
            self.listener.stop().await;
            return Ok(());
        }
        if settings.enabled && self.listener.is_listening() {
            return Ok(());
        }
        let port = self.start_on_a_free_port(settings.port).await?;
        let saved = self.save(Settings { enabled: true, port });
        if saved.is_err() {
            // Off in the settings means no open port.
            self.listener.stop().await;
        }
        saved
    }

    async fn start_on_a_free_port(&self, wanted: u16) -> TrailResult<u16> {
        for port in wanted..=wanted.saturating_add(Self::PORT_ATTEMPTS - 1) {
            match self.listener.start(port).await {
                Ok(()) => return Ok(port),
                Err(error) if error.detail_value("reason") == Some(WEB_MIRROR_PORT_IN_USE_REASON) => {
                    LOG.notice(
                        "The web mirror's port is in use; trying the next one",
                        &[("port", LogValue::public(port))],
                    );
                }
                Err(error) => return Err(error),
            }
        }
        Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            format!("The web mirror could not open a port from {wanted}."),
        )
        .retryable(true)
        .detail("reason", WEB_MIRROR_PORT_IN_USE_REASON))
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn settings(&self) -> Settings {
        let mut state = self.state();
        *state.cached.get_or_insert_with(|| self.load())
    }

    fn save(&self, settings: Settings) -> TrailResult<()> {
        let mut state = self.state();
        if state.cached == Some(settings) && self.file.exists() {
            return Ok(());
        }
        let failed = |cause: &dyn std::fmt::Display| could_not_save("web mirror settings", &self.file, cause);
        let data = foundation_json::encode(&settings, Layout::Pretty, Slashes::Escaped).map_err(|e| failed(&e))?;
        crate::atomic_file::write_creating_folder(&self.file, &data).map_err(|e| failed(&e))?;
        state.cached = Some(settings);
        drop(state);
        LOG.info(
            "Web mirror settings changed",
            &[("enabled", LogValue::public(settings.enabled)), ("port", LogValue::public(settings.port))],
        );
        Ok(())
    }

    fn load(&self) -> Settings {
        let default = Settings { enabled: false, port: Self::DEFAULT_PORT };
        if !self.file.exists() {
            return default;
        }
        let loaded = std::fs::read(&self.file)
            .map_err(|error| LogValue::error(&error))
            .and_then(|data| serde_json::from_slice::<Settings>(&data).map_err(|error| LogValue::error(&error)));
        match loaded {
            Ok(settings) if settings.port != 0 => settings,
            Ok(_) => default,
            Err(reason) => {
                LOG.warning(
                    "Web mirror settings could not be read; it stays off",
                    &[("path", LogValue::private(self.file.display())), ("reason", reason)],
                );
                default
            }
        }
    }
}
