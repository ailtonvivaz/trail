//! One passive companion task per started device whose namespace registered companions.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::future::join_all;
use trail_base::{DeviceId, DeviceNamespace, OwnedTask};
use trail_daemon_runtime::DaemonRuntimeService;
use trail_device::{DeviceDiscoverySnapshot, DeviceObservedState};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::SessionGenerationCompanion;

use crate::{DaemonFeature, ShutdownStage};

static LOG: Logger = Logger::new(Area::Daemon, "session-companions");

#[derive(Default)]
struct Running {
    tasks: HashMap<DeviceId, OwnedTask<()>>,
    stopped: bool,
}

pub(crate) struct SessionCompanions {
    runtime: Arc<DaemonRuntimeService>,
    companions: HashMap<DeviceNamespace, Vec<Arc<dyn SessionGenerationCompanion>>>,
    running: Mutex<Running>,
}

impl SessionCompanions {
    pub(crate) fn new(
        runtime: Arc<DaemonRuntimeService>,
        registered: Vec<Arc<dyn SessionGenerationCompanion>>,
    ) -> Self {
        let mut companions: HashMap<DeviceNamespace, Vec<_>> = HashMap::new();
        for companion in registered {
            companions.entry(companion.namespace()).or_default().push(companion);
        }
        Self { runtime, companions, running: Mutex::default() }
    }

    fn running(&self) -> MutexGuard<'_, Running> {
        self.running.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn start(&self, device_id: &DeviceId) -> Option<OwnedTask<()>> {
        let companions = self.companions.get(&device_id.namespace())?.clone();
        LOG.debug(
            "Starting session generation companions",
            &[("device", LogValue::public(device_id.clone())), ("count", LogValue::public(companions.len()))],
        );
        let runtime = self.runtime.clone();
        let device_id = device_id.clone();
        Some(OwnedTask::spawn(async move {
            let running =
                companions.iter().map(|companion| companion.run_companion(runtime.session_generations(&device_id)));
            join_all(running).await;
        }))
    }
}

#[async_trait]
impl DaemonFeature for SessionCompanions {
    async fn devices_observed(&self, snapshot: &DeviceDiscoverySnapshot) {
        if self.companions.is_empty() {
            return;
        }
        let started: Vec<_> = snapshot
            .devices
            .iter()
            .filter(|device| device.observed_state == DeviceObservedState::Started)
            .map(|device| &device.device_id)
            .collect();
        let mut running = self.running();
        if running.stopped {
            return;
        }
        for device_id in &started {
            if !running.tasks.contains_key(*device_id)
                && let Some(task) = self.start(device_id)
            {
                running.tasks.insert((*device_id).clone(), task);
            }
        }
        running.tasks.retain(|device_id, _| {
            let keep = started.contains(&device_id);
            if !keep {
                LOG.debug("Stopping session generation companions", &[("device", LogValue::public(device_id.clone()))]);
            }
            keep
        });
    }

    fn shutdown_stage(&self) -> ShutdownStage {
        ShutdownStage::Connections
    }

    async fn shutdown(&self) {
        let mut running = self.running();
        running.stopped = true;
        running.tasks.clear();
    }
}
