//! The iOS Simulator platform setup provider.
//!
//! Detection is always recomputed, never remembered. Inputs, all under the Xcode Trail already
//! resolved (the same `DEVELOPER_DIR` as the rest of Trail):
//!
//! - `xcrun simctl runtime match list -j`: the runtime build matched to the iphoneos SDK;
//! - `xcrun simctl runtime list -j`: installed images (`state == "Ready"`);
//! - `xcrun simctl list -j runtimes` / `devices` / `devicetypes`;
//! - Apple's download index (size of that build) and the free disk space.
//!
//! Simulators are created in CoreSimulator's default device set, the one Trail lists and watches.

use std::path::PathBuf;
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Buffering, DevicePlatform, EventStream, TrailResult, event_stream};
use trail_device::{
    PlatformSetupEntry, PlatformSetupPhase, PlatformSetupProgress, PlatformSetupProgressSink, PlatformSetupProvider,
    PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStepKind,
};
use trail_ios_toolchain::{
    IosSimulatorToolchain, IosSimulatorToolchainError, IosSimulatorToolchainResolver, LOG,
    ios_simulator_device_set_changes,
};
use trail_logging::LogValue;

use crate::disk_space::{HostDiskSpaceReading, SystemHostDiskSpaceReader};
use crate::download_index::SimulatorDownloadIndex;
use crate::process_launching::{PosixSetupProcessLauncher, SetupProcessLaunching};
use crate::runtime_watcher::IosSimulatorRuntimeWatcher;
use crate::setup_run::SetupCancellationTimings;
use crate::tool_running::{SimulatorXcodeToolRunner, XcodeToolRunning};

pub type ToolchainResolution = Result<IosSimulatorToolchain, IosSimulatorToolchainError>;
/// Asked on every detection and every step. It may block.
pub type ToolchainSource = Arc<dyn Fn() -> ToolchainResolution + Send + Sync>;
pub type ChangesSource = Arc<dyn Fn() -> EventStream<()> + Send + Sync>;

/// What the provider is made of; `new` fills the production pieces around the two that have no
/// default.
pub struct IosSetupParts {
    pub toolchain: ToolchainSource,
    pub index: SimulatorDownloadIndex,
    pub runner: Arc<dyn XcodeToolRunning>,
    pub disk: Arc<dyn HostDiskSpaceReading>,
    pub device_set_changes: ChangesSource,
    pub runtime_changes: ChangesSource,
    pub launcher: Arc<dyn SetupProcessLaunching>,
    pub cancellation: SetupCancellationTimings,
}

impl IosSetupParts {
    pub fn new(toolchain: ToolchainSource, index: SimulatorDownloadIndex) -> Self {
        Self {
            toolchain,
            index,
            runner: Arc::new(SimulatorXcodeToolRunner::default()),
            disk: Arc::new(SystemHostDiskSpaceReader::default()),
            device_set_changes: Arc::new(ios_simulator_device_set_changes),
            runtime_changes: Arc::new(|| {
                let folders = IosSimulatorRuntimeWatcher::DEFAULT_FOLDERS.map(PathBuf::from).to_vec();
                IosSimulatorRuntimeWatcher::changes(folders, IosSimulatorRuntimeWatcher::SETTLE)
            }),
            launcher: Arc::new(PosixSetupProcessLauncher),
            cancellation: SetupCancellationTimings::STANDARD,
        }
    }
}

pub struct IosPlatformSetupProvider {
    pub(crate) parts: IosSetupParts,
}

impl IosPlatformSetupProvider {
    pub fn new(parts: IosSetupParts) -> Self {
        Self { parts }
    }

    /// The production wiring: the Xcode `resolver` finds on every detection, and the download index
    /// cached at `index_cache_file` (`TRAIL_HOME/cache/simulator-index.plist`).
    pub fn production(resolver: IosSimulatorToolchainResolver, index_cache_file: impl Into<PathBuf>) -> Self {
        let toolchain: ToolchainSource = Arc::new(move || resolver.resolve());
        Self::new(IosSetupParts::new(toolchain, SimulatorDownloadIndex::new(index_cache_file)))
    }

    /// `None` when the lookup itself did not finish.
    pub(crate) async fn resolve_toolchain(&self) -> Option<ToolchainResolution> {
        let source = self.parts.toolchain.clone();
        tokio::task::spawn_blocking(move || source())
            .await
            .inspect_err(|error| LOG.debug("The toolchain lookup failed", &[("error", LogValue::error(error))]))
            .ok()
    }
}

#[async_trait]
impl PlatformSetupProvider for IosPlatformSetupProvider {
    fn platform(&self) -> DevicePlatform {
        DevicePlatform::Ios
    }

    async fn detect(&self) -> PlatformSetupEntry {
        self.detect_entry(&PlatformSetupRunInput::default()).await
    }

    /// `build` (or `system_version`, resolved through the catalog) plans for that runtime instead of
    /// the one the SDK matches (`trail setup start ios --build 24C5049d`). A model, a system version
    /// or a name is an add-device request: the plan is that combination's
    /// `[download?, install?, createDevice]` even when the platform is ready.
    async fn detect_requested(&self, requested: &PlatformSetupRunInput) -> TrailResult<PlatformSetupEntry> {
        Ok(self.detect_entry(requested).await)
    }

    /// A simulator created or deleted outside Trail (the device set's files), or a runtime installed
    /// or removed outside Trail (the entries of the runtime folders). Both are push signals by
    /// file-system events; nothing polls.
    fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let forwarders = [(self.parts.device_set_changes)(), (self.parts.runtime_changes)()].map(|mut source| {
            let sender = sender.clone();
            tokio::spawn(async move {
                while source.next().await.is_some() {
                    sender.send(());
                }
            })
            .abort_handle()
        });
        sender.on_termination(move |_| forwarders.iter().for_each(|forwarder| forwarder.abort()));
        stream
    }

    async fn run(
        &self,
        step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        match step {
            // One `xcodebuild -downloadPlatform` run downloads and installs.
            PlatformSetupStepKind::Download => self.download(&input, &progress).await?,
            // Covered by the download step; the kind stays for the contract.
            PlatformSetupStepKind::Install => {
                LOG.debug("Install step skipped: the download run installs the runtime.", &[]);
            }
            PlatformSetupStepKind::Remove => {
                return Err(trail_device::PlatformSetupRunError::failed(
                    trail_device::PlatformSetupFailureClass::Tool,
                    "This platform does not support removal.",
                )
                .into());
            }
            PlatformSetupStepKind::CreateDevice => {
                progress(PlatformSetupProgress::new(PlatformSetupPhase::Creating));
                self.create_device(&input).await?;
            }
        }
        Ok(())
    }
}
