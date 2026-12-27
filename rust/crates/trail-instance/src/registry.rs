use super::{Instance, InstanceControl, InstanceEngine, InstanceState, disconnected, unavailable};
use crate::connection::Connection;
use async_trait::async_trait;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use tokio::sync::Mutex as AsyncMutex;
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

static LOG: Logger = Logger::new(Area::Runtime, "app-instances");

#[derive(Clone)]
struct Entry {
    info: Instance,
    device: DeviceDescriptor,
    control: Arc<dyn InstanceControl>,
}

/// The host also retains observers, streams and Session holds above the coordinator.
#[async_trait]
pub trait InstanceRetirement: Send + Sync {
    async fn retire(&self, id: &DeviceId) -> TrailResult<()>;
}

#[derive(Default)]
struct State {
    current: Option<Entry>,
    last_discarded: Option<DeviceId>,
    runtime: Weak<RuntimeCoordinator>,
    host: Option<Weak<dyn InstanceRetirement>>,
}

/// One lifecycle transition at a time. Snapshot and Session access never wait on an engine.
pub struct Instances {
    engines: Vec<Arc<dyn InstanceEngine>>,
    clock: SharedClock,
    state: Mutex<State>,
    transition: AsyncMutex<()>,
    changes: ChangeSignal<()>,
    shutdown: CancellationToken,
}

impl Instances {
    pub fn new(engines: Vec<Arc<dyn InstanceEngine>>, clock: SharedClock) -> Arc<Self> {
        Arc::new(Self {
            engines,
            clock,
            state: Mutex::default(),
            transition: AsyncMutex::new(()),
            changes: ChangeSignal::new(),
            shutdown: CancellationToken::new(),
        })
    }

    pub fn bind(&self, runtime: &Arc<RuntimeCoordinator>) {
        self.state().runtime = Arc::downgrade(runtime);
    }

    pub fn bind_host(&self, host: Weak<dyn InstanceRetirement>) {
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
        self.state().current.iter().map(|entry| entry.info.clone()).collect()
    }

    pub fn changes(&self) -> EventStream<()> {
        self.changes.changes(None)
    }

    fn ready(&self, id: &DeviceId) -> Option<Entry> {
        self.state()
            .current
            .as_ref()
            .filter(|entry| {
                entry.info.device_id == *id
                    && entry.info.state == InstanceState::Ready
                    && !entry.control.ended().is_cancelled()
            })
            .cloned()
    }

    pub fn device(&self, id: &DeviceId) -> Option<DeviceDescriptor> {
        self.ready(id).map(|entry| entry.device)
    }

    pub async fn recover(&self) {
        for engine in &self.engines {
            if let Err(error) = engine.recover().await {
                LOG.debug("App instance recovery needs attention", &[("error.code", LogValue::public(error.code))]);
            }
        }
    }

    /// Dropping the caller requests cancellation. The owned task keeps the admission slot
    /// through rollback, even when the CLI has already gone away.
    pub async fn open(self: &Arc<Self>, build: PathBuf) -> TrailResult<Instance> {
        let cancel = self.shutdown.child_token();
        let guard = cancel.clone().drop_guard();
        let this = self.clone();
        let (accepted, acknowledgment) = tokio::sync::oneshot::channel();
        let (reply, result) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            let outcome = this.clone().admit(build, cancel).await;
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

    async fn admit(self: Arc<Self>, build: PathBuf, cancel: CancellationToken) -> TrailResult<Instance> {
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
        let engine = self
            .engines
            .iter()
            .find(|e| e.namespace() == namespace)
            .ok_or_else(|| unavailable("instance_host_unsupported"))?;
        let busy = || {
            TrailError::new(TrailErrorCode::ClaimConflict, "Discard the current app instance before opening another.")
                .detail("reason", "instance_in_use")
        };
        let _transition = self.transition.try_lock().map_err(|_| busy())?;
        if self.state().current.is_some() {
            return Err(busy());
        }
        if cancel.is_cancelled() {
            return Err(cancelled());
        }
        // A previous process may have died between admission and publication.
        engine.recover().await?;
        let id = DeviceId::new(namespace, uuid::Uuid::new_v4().simple().to_string())?;
        let opened = engine.open(&build, &id, cancel.clone()).await?;
        let validate = || {
            PerceptionRequest::new(&opened.application_id)?;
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
        let info = Instance {
            device_id: id.clone(),
            application_id: opened.application_id,
            engine: opened.engine,
            version: opened.version,
            state: InstanceState::Ready,
            operations: opened.control.operations(),
        };
        let ended = opened.control.ended();
        self.state().current = Some(Entry { info: info.clone(), device, control: opened.control });
        self.changes.notify_all();
        let weak = Arc::downgrade(&self);
        tokio::spawn(async move {
            ended.cancelled().await;
            if let Some(instances) = weak.upgrade()
                && instances.list().iter().any(|item| item.device_id == id && item.state == InstanceState::Ready)
                && let Err(error) = instances.close(&id).await
            {
                LOG.debug("An ended instance could not be reclaimed", &[("error.code", LogValue::public(error.code))]);
            }
        });
        Ok(info)
    }

    /// Withdraw the target synchronously, while the caller still holds the Run reservation
    /// lock. The owned teardown continues even when that caller disconnects.
    pub fn discard(self: &Arc<Self>, id: DeviceId) -> impl Future<Output = TrailResult<()>> + Send + 'static {
        {
            let mut state = self.state();
            if let Some(entry) = state.current.as_mut().filter(|entry| entry.info.device_id == id) {
                entry.info.state = InstanceState::Discarding;
                entry.info.operations.clear();
            }
        }
        let this = self.clone();
        let task = tokio::spawn(async move { this.close(&id).await });
        async move { task.await.map_err(|_| disconnected())? }
    }

    async fn close(&self, id: &DeviceId) -> TrailResult<()> {
        let _transition = self.transition.lock().await;
        let (control, host, runtime) = {
            let mut state = self.state();
            if state.last_discarded.as_ref() == Some(id) {
                return Ok(());
            }
            let entry =
                state.current.as_mut().filter(|entry| entry.info.device_id == *id).ok_or_else(|| missing(id))?;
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
                state.current = None;
                state.last_discarded = Some(id.clone());
            } else if let Some(entry) = state.current.as_mut() {
                entry.info.state = InstanceState::CleanupRequired;
            }
        }
        self.changes.notify_all();
        result
    }

    pub async fn shutdown(&self) -> TrailResult<()> {
        self.shutdown.cancel();
        let id = {
            let _transition = self.transition.lock().await;
            self.state().current.as_ref().map(|entry| entry.info.device_id.clone())
        };
        if let Some(id) = id {
            self.close(&id).await?;
        }
        Ok(())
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
            token.ordinal,
            self.instances.clock.clone(),
        )))
    }
    async fn recover_session_absence(&self, _: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, vec![])
    }
    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}
