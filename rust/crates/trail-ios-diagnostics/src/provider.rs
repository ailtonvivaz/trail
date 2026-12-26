//! The logs, crashes, performance and app data tools of the iOS Simulators.

use std::path::PathBuf;
use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{FileTreeWatcher, FileTreeWatching, PerformanceSamplingCoordinator};
use trail_ios_toolchain::{IosSimulatorConfiguration, SharedCommandExecutor};
use trail_tools::{
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use crate::{
    IosDiagnosticReportsScanner, IosProcessSampling, IosSimulatorLogFollowing, IosSimulatorToolsPolicy,
    LibprocIosProcessSampler, SubprocessIosSimulatorLogFollower,
};

#[derive(Clone)]
pub struct IosSimulatorDiagnosticsProvider {
    pub(crate) configuration: IosSimulatorConfiguration,
    pub(crate) executor: SharedCommandExecutor,
    pub(crate) log_follower: Arc<dyn IosSimulatorLogFollowing>,
    pub(crate) process_sampler: Arc<dyn IosProcessSampling>,
    /// Shared by the copies, so two samples of one Session target never overlap.
    pub(crate) performance_sampling: Arc<PerformanceSamplingCoordinator>,
    pub(crate) policy: IosSimulatorToolsPolicy,
    pub(crate) folder_watcher: Arc<dyn FileTreeWatching>,
    pub(crate) reports: IosDiagnosticReportsScanner,
}

impl IosSimulatorDiagnosticsProvider {
    pub const PROVIDER_ID: &'static str = "ios-simulator-tools";

    pub fn new(configuration: IosSimulatorConfiguration, executor: SharedCommandExecutor, clock: SharedClock) -> Self {
        Self {
            configuration,
            executor,
            log_follower: Arc::new(SubprocessIosSimulatorLogFollower),
            process_sampler: Arc::new(LibprocIosProcessSampler),
            performance_sampling: Arc::new(PerformanceSamplingCoordinator::new()),
            policy: IosSimulatorToolsPolicy::default(),
            folder_watcher: Arc::new(FileTreeWatcher::new(clock)),
            reports: IosDiagnosticReportsScanner::default(),
        }
    }

    #[must_use]
    pub fn with_policy(mut self, policy: IosSimulatorToolsPolicy) -> Self {
        self.policy = policy;
        self
    }

    #[must_use]
    pub fn with_log_follower(mut self, follower: Arc<dyn IosSimulatorLogFollowing>) -> Self {
        self.log_follower = follower;
        self
    }

    #[must_use]
    pub fn with_process_sampler(mut self, sampler: Arc<dyn IosProcessSampling>) -> Self {
        self.process_sampler = sampler;
        self
    }

    #[must_use]
    pub fn with_crash_reports(mut self, directories: Vec<PathBuf>) -> Self {
        self.reports = IosDiagnosticReportsScanner::new(directories);
        self
    }

    pub(crate) fn require_ios_simulator(&self, context: &ToolSessionContext) -> TrailResult<()> {
        let actual = context.device_id().namespace();
        if actual == DeviceNamespace::IosSimulator {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The iOS Simulator Tools provider cannot serve this device namespace.",
        )
        .detail("providerId", Self::PROVIDER_ID)
        .detail("expectedNamespace", DeviceNamespace::IosSimulator.as_str())
        .detail("actualNamespace", actual.as_str())
        .detail("deviceId", context.device_id().as_str())
        .detail("sessionId", context.session_id()))
    }

    pub(crate) fn require_crash_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        if device_id.namespace() == DeviceNamespace::IosSimulator {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The iOS Simulator crash watcher cannot serve this device namespace.",
        )
        .detail("deviceId", device_id.as_str()))
    }

    /// The catalog entries of the tools this provider serves.
    pub fn capabilities() -> [ToolCapabilityAvailability; 3] {
        let ready = |id: ToolCapabilityId, operations: &[&str]| {
            let operations = operations
                .iter()
                .map(|operation| ToolOperationAvailability::new(*operation, ToolCapabilityStatus::Ready, None))
                .collect();
            ToolCapabilityAvailability::new(id, ToolCapabilityStatus::Ready, operations, None)
        };
        [
            ready(ToolCapabilityId::AppData, &["listSources", "readContent", "readTable"]),
            ready(ToolCapabilityId::Logs, &["backfill", "follow"]),
            ready(ToolCapabilityId::Performance, &["sample"]),
        ]
    }
}
