//! Where each device plays on the host: what the daemon keeps on disk for it, which platform routes
//! it, and who is behind a change.

use std::collections::{HashMap, HashSet};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use trail_base::{
    Buffering, DeviceEnvironment, DeviceId, DeviceNamespace, EventStream, OwnedTask, SharedClock, TrailError,
    TrailErrorCode, TrailResult, event_stream,
};
use trail_daemon_runtime::DaemonRuntimeService;
use trail_device::{DeviceDescriptor, DeviceDiscoverySnapshot, DeviceObservedState};
use trail_host::DaemonSecureFile;
use trail_runtime::SessionClientKind;
use trail_tools::{
    HostSoundOutputs, NoHostSoundOutputs, SavedSoundOutputs, SoundOutputActivity, SoundOutputController,
    SoundOutputDestination, SoundOutputProvider, SoundOutputRoute, SoundOutputStore, SoundOutputSupport,
    SoundOutputUnsupported,
};

use crate::{DaemonFeature, ShutdownStage};

/// `sound-outputs.json` in the daemon's data folder: each device's chosen output and the route Trail
/// put on it.
struct DaemonSoundOutputStore {
    file: PathBuf,
}

impl DaemonSoundOutputStore {
    const MAXIMUM_BYTES: usize = 1_024 * 1_024;

    fn new(data_directory: &Path) -> Self {
        Self { file: data_directory.join("sound-outputs.json") }
    }
}

fn internal(error: impl std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, error.to_string())
}

impl SoundOutputStore for DaemonSoundOutputStore {
    fn load(&self) -> TrailResult<SavedSoundOutputs> {
        if let Err(error) = std::fs::symlink_metadata(&self.file)
            && error.kind() == ErrorKind::NotFound
        {
            return Ok(SavedSoundOutputs::default());
        }
        let bytes = DaemonSecureFile::read_user_only(&self.file, Self::MAXIMUM_BYTES).map_err(internal)?;
        serde_json::from_slice(&bytes).map_err(internal)
    }

    fn save(&self, outputs: &SavedSoundOutputs) -> TrailResult<()> {
        let bytes = serde_json::to_vec_pretty(outputs).map_err(internal)?;
        if let Some(directory) = self.file.parent() {
            DaemonSecureFile::prepare_directory(directory).map_err(internal)?;
        }
        DaemonSecureFile::write_atomically(&bytes, &self.file).map_err(internal)
    }
}

/// One sound output provider per device namespace. A namespace without one plays as it always did.
#[derive(Default)]
pub struct SoundOutputProviders {
    providers: HashMap<DeviceNamespace, Arc<dyn SoundOutputProvider>>,
}

impl SoundOutputProviders {
    pub fn new(providers: impl IntoIterator<Item = (DeviceNamespace, Arc<dyn SoundOutputProvider>)>) -> Self {
        Self { providers: providers.into_iter().collect() }
    }

    fn of(&self, device_id: &DeviceId) -> Option<&Arc<dyn SoundOutputProvider>> {
        self.providers.get(&device_id.namespace())
    }
}

#[async_trait]
impl SoundOutputProvider for SoundOutputProviders {
    async fn support(&self, device_id: &DeviceId) -> SoundOutputSupport {
        match self.of(device_id) {
            Some(provider) => provider.support(device_id).await,
            None => SoundOutputSupport::unsupported(SoundOutputUnsupported::Unavailable),
        }
    }

    async fn apply(
        &self,
        destination: &SoundOutputDestination,
        route: Option<&SoundOutputRoute>,
        device_id: &DeviceId,
    ) -> TrailResult<Option<SoundOutputRoute>> {
        match self.of(device_id) {
            Some(provider) => provider.apply(destination, route, device_id).await,
            None => Ok(None),
        }
    }

    fn activity(&self, device_id: &DeviceId) -> EventStream<SoundOutputActivity> {
        match self.of(device_id) {
            Some(provider) => provider.activity(device_id),
            // Its sender goes here, which ends it.
            None => event_stream(Buffering::Newest(1)).1,
        }
    }

    async fn stopped(&self, device_id: &DeviceId) {
        if let Some(provider) = self.of(device_id) {
            provider.stopped(device_id).await;
        }
    }
}

/// How the daemon reaches the host's outputs; the default changes nothing.
pub struct DaemonSoundOutputs {
    pub provider: Arc<dyn SoundOutputProvider>,
    pub host: Arc<dyn HostSoundOutputs>,
    /// Which physical devices send sound to this host with their screen.
    pub routes_physical: fn(&DeviceDescriptor) -> bool,
}

impl Default for DaemonSoundOutputs {
    fn default() -> Self {
        Self {
            provider: Arc::new(SoundOutputProviders::default()),
            host: Arc::new(NoHostSoundOutputs),
            routes_physical: |_| false,
        }
    }
}

/// Whether an agent is behind a client. A person uses the apps, or types commands in a terminal, whose
/// session the CLI then gives as its instance; under an agent it gives the agent's.
fn is_agent(client_kind: SessionClientKind, client_instance_id: &str) -> bool {
    match client_kind {
        SessionClientKind::Mcp => true,
        SessionClientKind::Cli => !client_instance_id.starts_with("cli-term-"),
        _ => false,
    }
}

/// The controller of the devices' sound, told who uses each device and which ones are on.
pub(crate) struct SoundOutputs {
    pub(crate) controller: SoundOutputController,
    runtime: Arc<DaemonRuntimeService>,
    routes_physical: fn(&DeviceDescriptor) -> bool,
    follow: Mutex<Vec<OwnedTask<()>>>,
}

impl SoundOutputs {
    pub(crate) fn new(
        runtime: Arc<DaemonRuntimeService>,
        outputs: DaemonSoundOutputs,
        data_directory: &Path,
        clock: SharedClock,
    ) -> Self {
        let store = Arc::new(DaemonSoundOutputStore::new(data_directory));
        let controller = SoundOutputController::new(outputs.provider, outputs.host, store, clock);
        Self { controller, runtime, routes_physical: outputs.routes_physical, follow: Mutex::default() }
    }

    fn follow(&self) -> MutexGuard<'_, Vec<OwnedTask<()>>> {
        self.follow.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Follows which agent controls each device, and the host's outputs.
    pub(crate) fn start_following(&self) {
        let (controller, runtime) = (self.controller.clone(), self.runtime.clone());
        let control = OwnedTask::spawn(async move {
            let mut changes = runtime.device_control_changes();
            while let Some(devices) = changes.next().await {
                for device_id in &devices {
                    let agent = runtime.device_control_holder(device_id).filter(|holder| {
                        // A person wants to hear the device they use.
                        is_agent(holder.client_kind, &holder.client_instance_id)
                    });
                    let name = agent.as_ref().map(|agent| agent.display_label());
                    let agent = agent.as_ref().map(|agent| agent.client_instance_id.as_str());
                    controller.agent_changed(agent, name.as_deref(), device_id).await;
                }
            }
        });
        let controller = self.controller.clone();
        let host = OwnedTask::spawn(async move { controller.follow_host().await });
        *self.follow() = vec![control, host];
    }

    pub(crate) fn stop_following(&self) {
        self.follow().clear();
    }
}

#[async_trait]
impl DaemonFeature for SoundOutputs {
    async fn devices_observed(&self, snapshot: &DeviceDiscoverySnapshot) {
        // A device another Trail drives plays where that Trail says.
        let started: HashSet<DeviceId> = snapshot
            .devices
            .iter()
            .filter(|device| device.observed_state == DeviceObservedState::Started)
            .filter(|device| {
                device.device_id.namespace().environment() != DeviceEnvironment::Physical
                    || (self.routes_physical)(device)
            })
            .map(|device| device.device_id.clone())
            .filter(|device_id| self.runtime.foreign_holder(device_id).is_none())
            .collect();
        self.controller.devices_observed(&started).await;
    }

    fn shutdown_stage(&self) -> ShutdownStage {
        ShutdownStage::SoundOutput
    }

    async fn shutdown(&self) {
        self.controller.shutdown().await;
    }
}

#[cfg(test)]
mod tests {
    use trail_tools::{SavedSoundOutput, SoundOutputPreference};

    use super::*;

    #[test]
    fn a_command_typed_in_a_terminal_is_a_persons() {
        for (kind, instance, agent) in [
            (SessionClientKind::Cli, "cli-term-pid-7", false),
            (SessionClientKind::Cli, "cli-claude-1", true),
            (SessionClientKind::Cli, "cli-task-1", true),
            (SessionClientKind::Mcp, "one", true),
            (SessionClientKind::Desktop, "one", false),
            (SessionClientKind::Remote, "one", false),
        ] {
            assert_eq!(is_agent(kind, instance), agent, "{instance}");
        }
    }

    #[test]
    fn the_choices_are_read_back_from_the_data_folder() {
        let folder = tempfile::tempdir().unwrap();
        let store = DaemonSoundOutputStore::new(folder.path());
        assert_eq!(store.load().unwrap(), SavedSoundOutputs::default());

        let preference =
            SoundOutputPreference { output: Some("system".to_owned()), ..SoundOutputPreference::default() };
        let saved = SavedSoundOutput { preference, ..SavedSoundOutput::default() };
        let outputs = SavedSoundOutputs::from([("ios-simulator:SIMULATOR".to_owned(), saved)]);
        store.save(&outputs).unwrap();
        assert_eq!(store.load().unwrap(), outputs);
    }
}
