use super::{Instance, InstanceControl, InstanceEngine, InstanceState, disconnected, unavailable};
use crate::connection::Connection;
use async_trait::async_trait;
use std::collections::{BTreeMap, VecDeque};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use tokio::sync::{Mutex as AsyncMutex, OnceCell, RwLock};
use tokio_util::sync::CancellationToken;
use trail_base::{
    Capabilities, ChangeSignal, DeviceId, DeviceNamespace, EventStream, SharedClock, TrailError, TrailErrorCode,
    TrailResult,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState, DeviceStartResult,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, PerceptionRequest, SessionSetupFailure,
    SessionTeardownReport,
};
use trail_session::{RuntimeCoordinator, RuntimePolicy, SessionAdapter};

pub(super) static LOG: Logger = Logger::new(Area::Runtime, "app-instances");

#[derive(Clone)]
struct Entry {
    info: Instance,
    device: DeviceDescriptor,
    control: Arc<dyn InstanceControl>,
    disposal: Arc<AsyncMutex<()>>,
    events: Arc<super::SimulationEvents>,
    metro_exits: Option<Arc<trail_diagnostics::ProcessExitWatcher>>,
    /// Trail never listens on the port this app may connect to.
    _port: Option<Arc<trail_host::GrantedPort>>,
}

/// The host also retains observers, streams and Session holds above the coordinator.
#[async_trait]
pub trait InstanceLifecycle: Send + Sync {
    async fn started(&self, instance: &Instance);
    async fn retire(&self, id: &DeviceId) -> TrailResult<()>;
}

#[derive(Default)]
struct State {
    current: BTreeMap<DeviceId, Entry>,
    // Lost replies may be retried after other instances have already closed.
    recently_discarded: VecDeque<DeviceId>,
    runtime: Weak<RuntimeCoordinator>,
    host: Option<Weak<dyn InstanceLifecycle>>,
}

/// Opens can overlap. Only shutdown drains admissions, and only the target being
/// discarded waits for its own teardown. Reads never take an engine lock.
pub struct Instances {
    pub(super) engines: Vec<Arc<dyn InstanceEngine>>,
    clock: SharedClock,
    sounds: Arc<dyn trail_screen_recording::ScreenVideoSoundFiles>,
    state: Mutex<State>,
    admissions: RwLock<()>,
    recovered: OnceCell<()>,
    changes: ChangeSignal<()>,
    shutdown: CancellationToken,
}

#[async_trait]
impl trail_tools::PcmSource for Instances {
    fn support(&self, device_id: &DeviceId) -> trail_tools::SoundOutputSupport {
        if self.ready(device_id).is_some_and(|entry| entry.control.supports_audio()) {
            trail_tools::SoundOutputSupport::default()
        } else {
            trail_tools::SoundOutputSupport::unsupported(trail_tools::SoundOutputUnsupported::Unavailable)
        }
    }

    async fn follow(
        &self,
        device_id: &DeviceId,
        hear: &(dyn for<'pcm> Fn(&'pcm [u8]) + Send + Sync),
    ) -> TrailResult<()> {
        let entry = self.ready(device_id).ok_or_else(|| missing(device_id))?;
        let source = entry.control.audio().await?;
        super::audio::play(source, self.sounds.as_ref(), self.clock.as_ref(), hear).await
    }
}

/// A local port that would let the app drive this computer's devices: adb's server and the consoles,
/// adb and gRPC ports an Android emulator takes by itself. On any other gRPC port, the emulators
/// Trail starts ask for a token. Trail's own ports are refused by `GrantedPort`.
fn reserved(port: u16) -> bool {
    let adb = std::env::var("ANDROID_ADB_SERVER_PORT").ok().and_then(|raw| raw.trim().parse().ok());
    adb == Some(port) || matches!(port, 5037 | 5554..=5683 | 8554..=8682)
}

impl Instances {
    pub fn new(engines: Vec<Arc<dyn InstanceEngine>>, clock: SharedClock) -> Arc<Self> {
        Self::with_sounds(engines, clock, Arc::new(trail_screen_recording::UnavailableScreenVideoSoundFiles))
    }

    pub fn with_sounds(
        engines: Vec<Arc<dyn InstanceEngine>>,
        clock: SharedClock,
        sounds: Arc<dyn trail_screen_recording::ScreenVideoSoundFiles>,
    ) -> Arc<Self> {
        Arc::new(Self {
            engines,
            clock,
            sounds,
            state: Mutex::default(),
            admissions: RwLock::new(()),
            recovered: OnceCell::new(),
            changes: ChangeSignal::new(),
            shutdown: CancellationToken::new(),
        })
    }

    pub fn bind(&self, runtime: &Arc<RuntimeCoordinator>) {
        self.state().runtime = Arc::downgrade(runtime);
    }

    pub fn bind_host(&self, host: Weak<dyn InstanceLifecycle>) {
        self.state().host = Some(host);
    }

    pub fn adapters(self: &Arc<Self>) -> Vec<Arc<dyn SessionAdapter>> {
        self.engines
            .iter()
            .map(|engine| {
                Arc::new(Adapter { instances: self.clone(), namespace: engine.namespace() }) as Arc<dyn SessionAdapter>
            })
            .collect()
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn list(&self) -> Vec<Instance> {
        self.state().current.values().map(|entry| entry.info.clone()).collect()
    }

    pub fn changes(&self) -> EventStream<()> {
        self.changes.changes(None)
    }

    /// Process-local resources can return to their defaults without the instance changing identity.
    pub fn app_relaunches(&self, id: &DeviceId) -> TrailResult<EventStream<()>> {
        Ok(self.events(id)?.relaunched.changes(None))
    }

    /// A disposable app has a unique device ID. Keep its Metro watcher here
    /// so that discarding the app also releases the process watch.
    pub fn metro_exits(&self, id: &DeviceId, app: &str) -> TrailResult<Arc<trail_diagnostics::ProcessExitWatcher>> {
        let entry = self.ready(id).ok_or_else(|| missing(id))?;
        if entry.info.application_id != app {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationNotInstalled,
                "This instance runs a different application.",
            ));
        }
        entry.metro_exits.ok_or_else(|| unavailable("get_react_native"))
    }

    /// Only instances with their own input signal can change recorder state.
    /// The subscription follows the app through a relaunch, independently of a Session lease.
    pub fn microphone_updates(
        &self,
        id: &DeviceId,
    ) -> TrailResult<Option<impl Fn() -> EventStream<()> + Send + Sync + use<>>> {
        let entry = self.ready(id).ok_or_else(|| missing(id))?;
        let microphone = entry.events.microphone.signal.clone();
        Ok(entry.control.supports(super::Feature::Microphone).then_some(move || microphone.changes(None)))
    }

    /// The app a source can be chosen for, with its control and signals.
    pub(crate) fn microphone_target(&self, id: &DeviceId) -> Option<super::microphone::Target> {
        let entry = self.ready(id).filter(|entry| entry.control.supports(super::Feature::MicrophoneSource))?;
        Some(super::microphone::Target {
            app: entry.info.application_id,
            control: entry.control,
            events: entry.events,
            clock: self.clock.clone(),
        })
    }

    fn ready(&self, id: &DeviceId) -> Option<Entry> {
        self.state()
            .current
            .get(id)
            .filter(|entry| entry.info.state == InstanceState::Ready && !entry.control.ended().is_cancelled())
            .cloned()
    }

    pub(crate) fn events(&self, id: &DeviceId) -> TrailResult<Arc<super::SimulationEvents>> {
        self.ready(id).map(|entry| entry.events).ok_or_else(|| missing(id))
    }

    fn is_published(&self, id: &DeviceId) -> bool {
        self.state().current.get(id).is_some_and(|entry| entry.info.state == InstanceState::Ready)
    }

    pub fn device(&self, id: &DeviceId) -> Option<DeviceDescriptor> {
        self.ready(id).map(|entry| entry.device)
    }

    pub async fn recover(&self) {
        // A recovery scan is a boot operation. Once new owners are admitted their
        // journals belong to live controls and must never be swept by a later open.
        self.recovered
            .get_or_init(|| async {
                for engine in &self.engines {
                    if let Err(error) = engine.recover().await {
                        LOG.debug(
                            "App instance recovery needs attention",
                            &[("error.code", LogValue::public(error.code))],
                        );
                    }
                }
            })
            .await;
    }

    /// Dropping the caller requests cancellation. The owned task finishes rollback
    /// even when the CLI has already gone away.
    pub async fn open(self: &Arc<Self>, build: PathBuf) -> TrailResult<Instance> {
        self.open_with_port(build, None).await
    }

    pub async fn open_with_port(self: &Arc<Self>, build: PathBuf, port: Option<i64>) -> TrailResult<Instance> {
        self.open_configured(build, super::OpenOptions { port, ..Default::default() }).await
    }

    pub fn require_sound_output(&self, id: &DeviceId) -> TrailResult<()> {
        let entry = self.ready(id).ok_or_else(|| missing(id))?;
        if !entry.control.supports_audio() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This instance has no live sound. Enable app audio when opening a supported build.",
            )
            .detail("reason", "instance_sound_output"));
        }
        Ok(())
    }

    pub fn recording_sound(&self, id: &DeviceId, request: Option<bool>, default: bool) -> TrailResult<bool> {
        let entry = self.ready(id).ok_or_else(|| missing(id))?;
        if request == Some(true) && !entry.control.supports_audio() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This instance cannot provide app audio. Enable video sound when opening a supported build.",
            )
            .detail("reason", "instance_video_sound"));
        }
        Ok(request.or(entry.info.device_sound).unwrap_or(default))
    }

    pub async fn open_configured(
        self: &Arc<Self>,
        build: PathBuf,
        request: super::OpenOptions,
    ) -> TrailResult<Instance> {
        let super::OpenOptions { port, device_sound, default_sound, metro, foldable, offline } = request;
        let loopback_port = port
            .map(|raw| {
                u16::try_from(raw).ok().and_then(std::num::NonZeroU16::new).ok_or_else(|| {
                    TrailError::new(TrailErrorCode::InvalidArgument, "Use a localhost port from 1 to 65535.")
                })
            })
            .transpose()?;
        let granted = loopback_port
            .map(|port| {
                let free = (!reserved(port.get())).then(|| trail_host::GrantedPort::grant(port.get())).flatten();
                free.ok_or_else(|| {
                    TrailError::new(
                        TrailErrorCode::InvalidArgument,
                        format!(
                            "Port {port} controls Trail, adb or an Android emulator on this computer. Use the port of your development server."
                        ),
                    )
                    .detail("reason", "instance_reserved_port")
                    .detail("port", port.to_string())
                })
            })
            .transpose()?;
        if metro && loopback_port.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Metro requires the port of a trusted local development server.",
            )
            .detail("reason", "instance_metro_port"));
        }
        let options = super::LaunchOptions {
            loopback_port,
            metro,
            foldable,
            offline,
            device_sound,
            capture_audio: device_sound.unwrap_or(default_sound),
        };
        let cancel = self.shutdown.child_token();
        let guard = cancel.clone().drop_guard();
        let this = self.clone();
        let (accepted, acknowledgment) = tokio::sync::oneshot::channel();
        let (reply, result) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            let outcome = this.clone().admit(build, options, granted, cancel).await;
            let id = outcome.as_ref().ok().map(|instance| instance.device_id.clone());
            // The returned value can be dropped in the queue before the caller polls again.
            let delivered = reply.send(outcome).is_ok();
            if let Some(id) = id
                && (!delivered || acknowledgment.await.is_err())
                && let Err(error) = this.close(&id).await
            {
                LOG.debug("Cancelled admission needs cleanup", &[("error.code", LogValue::public(error.code))]);
            }
        });
        let result = result.await.map_err(|_| disconnected())?;
        if result.is_ok() {
            accepted.send(()).map_err(|_| disconnected())?;
        }
        guard.disarm();
        result
    }

    async fn admit(
        self: Arc<Self>,
        build: PathBuf,
        options: super::LaunchOptions,
        granted: Option<trail_host::GrantedPort>,
        cancel: CancellationToken,
    ) -> TrailResult<Instance> {
        let namespace = match build.extension().and_then(|s| s.to_str()) {
            Some("app") if build.is_absolute() => DeviceNamespace::IosInstance,
            Some("apk") if build.is_absolute() => DeviceNamespace::AndroidInstance,
            _ => {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Provide an absolute path to a trusted .app or .apk build.",
                ));
            }
        };
        if options.foldable && namespace != DeviceNamespace::AndroidInstance {
            return Err(unavailable("instance_foldable_profile"));
        }
        if options.metro && namespace != DeviceNamespace::IosInstance {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This app instance cannot verify the identity of a Metro target.",
            )
            .detail("reason", "instance_metro_identity"));
        }
        let engine = self
            .engines
            .iter()
            .find(|e| e.namespace() == namespace)
            .ok_or_else(|| unavailable("instance_host_unsupported"))?;
        let _admission = self.admissions.read().await;
        self.recover().await;
        if cancel.is_cancelled() {
            return Err(cancelled());
        }
        let id = DeviceId::new(namespace, uuid::Uuid::new_v4().simple().to_string())?;
        let opened = engine.open(&build, &id, options, cancel.clone()).await?;
        let validate = || {
            PerceptionRequest::new(&opened.application_id)?;
            if opened.control.supports(super::Feature::Fold) != options.foldable {
                return Err(unavailable("instance_foldable_profile"));
            }
            if opened.control.supports(super::Feature::Metro) != options.metro {
                return Err(unavailable("instance_metro_policy"));
            }
            let mut init = DeviceDescriptorInit::new(
                id.clone(),
                &opened.application_id,
                format!("{} {}", opened.engine, opened.version),
                DeviceObservedState::Started,
                self.clock.now(),
            );
            init.boot_identity = Some(id.native_identifier().to_owned());
            let device = DeviceDescriptor::new(init)?;
            if cancel.is_cancelled() {
                return Err(cancelled());
            }
            if opened.control.ended().is_cancelled() {
                return Err(disconnected());
            }
            Ok(device)
        };
        let device = match validate() {
            Ok(device) => device,
            Err(error) => {
                opened.control.discard().await?;
                return Err(error);
            }
        };
        let mut status = opened.control.status_bar();
        let info = Instance {
            status_bar: status.as_mut().and_then(|rx| rx.borrow_and_update().clone()),
            device_id: id.clone(),
            application_id: opened.application_id,
            engine: opened.engine,
            version: opened.version,
            state: InstanceState::Ready,
            operations: opened.control.operations(),
            loopback_port: options.loopback_port,
            offline: opened.offline,
            device_sound: options.device_sound,
        };
        let ended = opened.control.ended();
        // Initialize host consumers before announcing the app. A concurrent discard
        // waits for their initialization just as it waits for another discard.
        let disposal = Arc::new(AsyncMutex::new(()));
        let _starting = disposal.lock().await;
        self.state().current.insert(
            id.clone(),
            Entry {
                info: info.clone(),
                device,
                control: opened.control,
                disposal: disposal.clone(),
                events: Arc::default(),
                _port: granted.map(Arc::new),
                metro_exits: options.metro.then(|| {
                    let label = format!("metro.{}", id.native_identifier());
                    Arc::new(trail_diagnostics::ProcessExitWatcher::new(label, self.clock.clone()))
                }),
            },
        );
        let host = self.state().host.as_ref().and_then(Weak::upgrade);
        if let Some(host) = host {
            host.started(&info).await;
        }
        self.changes.notify_all();
        if let Some(mut status) = status {
            let weak = Arc::downgrade(&self);
            let id = id.clone();
            let ended = ended.clone();
            tokio::spawn(async move {
                loop {
                    tokio::select! {
                        _ = ended.cancelled() => return,
                        changed = status.changed() => if changed.is_err() { return; },
                    }
                    let Some(registry) = weak.upgrade() else { return };
                    let next = status.borrow_and_update().clone();
                    let mut state = registry.state();
                    let Some(entry) = state.current.get_mut(&id) else { return };
                    if entry.info.state != InstanceState::Ready {
                        return;
                    }
                    if entry.info.status_bar != next {
                        entry.info.status_bar = next;
                        drop(state);
                        registry.changes.notify_all();
                    }
                }
            });
        }
        let weak = Arc::downgrade(&self);
        tokio::spawn(async move {
            ended.cancelled().await;
            if let Some(instances) = weak.upgrade()
                && instances.is_published(&id)
                && let Err(error) = instances.close(&id).await
            {
                LOG.debug("An ended instance could not be reclaimed", &[("error.code", LogValue::public(error.code))]);
            }
        });
        Ok(info)
    }

    /// Withdraw the target synchronously, while the caller still holds the Run reservation
    /// lock. The owned teardown continues even when that caller disconnects.
    pub fn discard(self: &Arc<Self>, id: DeviceId) -> impl Future<Output = TrailResult<()>> + Send + 'static + use<> {
        {
            let mut state = self.state();
            if let Some(entry) = state.current.get_mut(&id) {
                entry.info.state = InstanceState::Discarding;
                entry.info.operations.clear();
            }
        }
        let this = self.clone();
        let task = tokio::spawn(async move { this.close(&id).await });
        async move { task.await.map_err(|_| disconnected())? }
    }

    async fn close(&self, id: &DeviceId) -> TrailResult<()> {
        let disposal = {
            let state = self.state();
            if state.recently_discarded.contains(id) {
                return Ok(());
            }
            state.current.get(id).ok_or_else(|| missing(id))?.disposal.clone()
        };
        let _guard = disposal.lock().await;
        let (control, host, runtime) = {
            let mut state = self.state();
            // A concurrent discard of the same target finished while we waited.
            let Some(entry) = state.current.get_mut(id) else {
                return Ok(());
            };
            entry.info.state = InstanceState::Discarding;
            entry.info.operations.clear();
            (entry.control.clone(), state.host.as_ref().and_then(Weak::upgrade), state.runtime.upgrade())
        };
        self.changes.notify_all();
        let result = async {
            if let Some(host) = host {
                host.retire(id).await?;
            } else if let Some(runtime) = runtime {
                runtime.retire_instance(id).await?;
            }
            control.discard().await
        }
        .await;
        {
            let mut state = self.state();
            if result.is_ok() {
                state.current.remove(id);
                state.recently_discarded.push_front(id.clone());
                state.recently_discarded.truncate(256);
            } else if let Some(entry) = state.current.get_mut(id) {
                entry.info.state = InstanceState::CleanupRequired;
            }
        }
        self.changes.notify_all();
        result
    }

    pub async fn shutdown(self: &Arc<Self>) -> TrailResult<()> {
        self.shutdown.cancel();
        let targets = {
            let _drain = self.admissions.write().await;
            self.state().current.keys().cloned().collect::<Vec<_>>()
        };
        let mut pending = tokio::task::JoinSet::new();
        for id in targets {
            let this = self.clone();
            pending.spawn(async move { this.close(&id).await });
        }
        let mut result = Ok(());
        while let Some(joined) = pending.join_next().await {
            if let Err(error) = joined.unwrap_or_else(|_| Err(super::cleanup_required())) {
                LOG.debug("App instance shutdown needs cleanup", &[("error.code", LogValue::public(error.code))]);
                result = Err(error);
            }
        }
        result
    }
}

fn cancelled() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "Opening the app instance was cancelled.")
}

pub fn missing(id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotFound, "The local app instance is no longer available.")
        .detail("reason", "instance_ended")
        .detail("deviceId", id.as_str())
}

struct Adapter {
    namespace: DeviceNamespace,
    instances: Arc<Instances>,
}

impl Capabilities for Adapter {}

#[async_trait]
impl DeviceDiscoveryProvider for Adapter {
    fn adapter_id(&self) -> String {
        self.namespace.as_str().to_owned()
    }
    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(Vec::new())
    }
}

#[async_trait]
impl SessionAdapter for Adapter {
    fn namespace(&self) -> DeviceNamespace {
        self.namespace
    }
    async fn resolve_device(&self, id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        self.instances.device(id).filter(|_| id.namespace() == self.namespace).ok_or_else(|| missing(id))
    }
    async fn live_power_state(&self, id: &DeviceId) -> Option<DeviceObservedState> {
        Some(if self.instances.device(id).is_some() {
            DeviceObservedState::Started
        } else {
            DeviceObservedState::Stopped
        })
    }
    async fn start_device(&self, _: &DeviceId) -> TrailResult<DeviceStartResult> {
        Err(unavailable("instance_lifecycle"))
    }
    fn check_restart(&self, _: &DeviceId) -> TrailResult<()> {
        Err(unavailable("instance_lifecycle"))
    }
    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        _: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        let Some(entry) = self.instances.ready(&token.device_id).filter(|e| {
            e.device.device_id == device.device_id
                && e.device.boot_identity.as_deref() == Some(&token.boot_identity)
                && token.device_id.namespace() == self.namespace
        }) else {
            return Err(SessionSetupFailure { error: disconnected(), resource_absence_proven: true });
        };
        Ok(Arc::new(Connection::new(
            entry.info.application_id,
            entry.control,
            entry.events,
            token.ordinal,
            self.instances.clock.clone(),
            self.instances.sounds.clone(),
        )))
    }
    async fn recover_session_absence(&self, _: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, vec![])
    }
    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}
