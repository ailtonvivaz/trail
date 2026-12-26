//! The crash evidence of a physical device. Everything travels the Session's tunnel, so the watch
//! needs a Session generation and gets it as a passive access: no lease, valid for one generation,
//! opened by the monitor when it is ready and closed when it ends. Without one it answers
//! `device_not_ready`. What died while no Session was open enters through `history` on the next
//! generation.

use std::sync::Arc;

use async_trait::async_trait;
use trail_application::InstalledApplication;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_diagnostics::{
    CrashEvidenceProvider, CrashEvidenceSubscription, CrashSystemReport, CrashWatchTarget, Subscription,
};
use trail_ios_device_contracts::{
    IosDeviceCrashConnection, IosDeviceExpectedExits, IosDeviceProcessStart, IosDeviceServices,
};
use trail_logging::LogValue;
use trail_session::PassiveSessionAccess;

use crate::{
    IosDeviceCallError, IosDeviceCrashWatch, IosDeviceCrashWatcher, IosDeviceDiagnosticsProvider, IosDeviceLogsErrors,
    IosDeviceSelectedApplication, IosDeviceToolCall, IosDeviceToolsLog,
};

const BUFFERED_EVIDENCE: usize = 256;

/// What the watcher takes from the Session's generation, borrowed once; it keeps these.
pub struct IosDeviceCrashTools {
    pub services: Arc<dyn IosDeviceServices>,
    pub exits: Arc<IosDeviceExpectedExits>,
    /// Trail's launches, activations and URLs, with the launched pid when there is one.
    pub process_starts: EventStream<IosDeviceProcessStart>,
    /// Signals when the foreground reading sees the application processes change.
    pub application_changes: EventStream<()>,
    /// Signals when the Session's selected application changes.
    pub selection_changes: EventStream<()>,
    /// Signals on every lock or unlock of the device.
    pub lock_changes: EventStream<()>,
    /// Signals on every install, update, or removal of an app; `None` when the device does not push
    /// inventory changes.
    pub inventory_changes: Option<EventStream<()>>,
    pub selected_application: IosDeviceSelectedApplication,
}

#[async_trait]
impl CrashEvidenceProvider<PassiveSessionAccess> for IosDeviceDiagnosticsProvider {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosDevice
    }

    fn requires_session(&self) -> bool {
        true
    }

    async fn installed_applications(
        &self,
        target: &CrashWatchTarget<PassiveSessionAccess>,
    ) -> TrailResult<Vec<InstalledApplication>> {
        let services = borrowed_services(target).await?;
        let apps = services.installed_apps(false).await.map_err(|failure| {
            IosDeviceLogsErrors::trail_error(&failure, "crash watch applications", &target.device_id)
        })?;
        IosDeviceCrashWatcher::map_installed_applications(&apps)
    }

    async fn watch(&self, target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<CrashEvidenceSubscription> {
        let session = session_access(target)?;
        let device_id = target.device_id.clone();
        let borrowed_device = device_id.clone();
        let tools = IosDeviceToolCall::run_passive(
            session,
            {
                let device_id = device_id.clone();
                move |error| IosDeviceLogsErrors::map(error, "crash watch", &device_id)
            },
            move |connection: Arc<dyn IosDeviceCrashConnection>| async move {
                Self::borrow_crash_tools(connection, &borrowed_device).await
            },
        )
        .await?;
        let (sender, events) = event_stream(Buffering::Oldest(BUFFERED_EVIDENCE));
        let watcher = IosDeviceCrashWatcher::new(IosDeviceCrashWatch {
            udid: device_id.native_identifier().to_owned(),
            services: tools.services,
            expected_exits: tools.exits,
            applications: target.applications.clone(),
            configuration: self.crashes.clone(),
            events: sender.clone(),
            process_starts: Some(tools.process_starts),
            application_changes: Some(tools.application_changes),
            selection_changes: Some(tools.selection_changes),
            refresh_cues: Some(tools.lock_changes),
            inventory_changes: tools.inventory_changes,
            selected_application: tools.selected_application,
            now: self.now.clone(),
            pause: Arc::new(|duration| Box::pin(tokio::time::sleep(duration))),
        });
        if let Err(failure) = watcher.start().await {
            watcher.stop();
            return Err(IosDeviceLogsErrors::trail_error(&failure, "crash watch", &device_id));
        }
        let ended = watcher.clone();
        sender.on_termination(move |_| ended.stop());
        Ok(Subscription::new(events, move || {
            let watcher = watcher.clone();
            async move { watcher.stop() }
        }))
    }

    async fn history(&self, target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<Vec<CrashSystemReport>> {
        let services = borrowed_services(target).await?;
        IosDeviceCrashWatcher::read_history(
            target.device_id.native_identifier(),
            services,
            target.applications.clone(),
            self.crashes.clone(),
        )
        .await
        .map_err(|failure| IosDeviceLogsErrors::trail_error(&failure, "crash history", &target.device_id))
    }
}

impl IosDeviceDiagnosticsProvider {
    /// The device tools, the exits Trail asked for and the process-start cues of the Session's
    /// generation.
    pub async fn borrow_crash_tools(
        connection: Arc<dyn IosDeviceCrashConnection>,
        device_id: &DeviceId,
    ) -> Result<IosDeviceCrashTools, IosDeviceCallError> {
        let services = connection.device_services()?;
        let lock_changes = connection.device_lock_changes().await?;
        let inventory_changes = match connection.application_inventory_changes().await {
            Ok(changes) => Some(changes),
            Err(error) if error.code == TrailErrorCode::Cancelled => return Err(error.into()),
            Err(error) => {
                IosDeviceToolsLog::CRASHES.debug(
                    "application inventory signal unavailable for crash watch",
                    &[("device", LogValue::id(device_id.native_identifier())), ("error", LogValue::error(&error))],
                );
                None
            }
        };
        let exits = connection.expected_exits();
        let process_starts = connection.process_starts().subscribe();
        let application_changes = connection.application_process_changes();
        let selection_changes = connection.selected_application_changes();
        let selected_application: IosDeviceSelectedApplication = Arc::new(move || {
            let connection = connection.clone();
            Box::pin(async move { connection.selected_application_id().await })
        });
        Ok(IosDeviceCrashTools {
            services,
            exits,
            process_starts,
            application_changes,
            selection_changes,
            lock_changes,
            inventory_changes,
            selected_application,
        })
    }
}

/// Only the device tools, for a one-off reading: no signal channel is opened for it.
async fn borrowed_services(target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<Arc<dyn IosDeviceServices>> {
    let session = session_access(target)?;
    let device_id = target.device_id.clone();
    IosDeviceToolCall::run_passive(
        session,
        move |error| IosDeviceLogsErrors::map(error, "crash watch", &device_id),
        |connection: Arc<dyn IosDeviceCrashConnection>| async move {
            connection.device_services().map_err(IosDeviceCallError::from)
        },
    )
    .await
}

fn session_access(target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<&PassiveSessionAccess> {
    if target.device_id.namespace() != DeviceNamespace::IosDevice {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The physical iOS device crash watcher cannot serve this device namespace.",
        )
        .detail("deviceId", target.device_id.as_str()));
    }
    target.session.as_ref().ok_or_else(|| {
        TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "Crash evidence of a physical iPhone needs a Session generation.",
        )
        .retryable(true)
        .detail("deviceId", target.device_id.as_str())
        .detail("reason", "session_required")
    })
}
