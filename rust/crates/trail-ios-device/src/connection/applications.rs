//! The application operations of a physical iPhone, and the application in front. Every method
//! admits the call (the Session is open; launch, activate and URL also need the device unlocked,
//! which Trail never does itself) and delegates to the provider, where the rules live.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use trail_application::{
    ApplicationConnection, ApplicationContextConnection, ApplicationContextDemand, ApplicationContextHeartbeat,
    ApplicationContextObservationStream, ApplicationDetails, ApplicationIcon, ApplicationLaunchOptions,
    InstalledApplication,
};
use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceLockErrors, DeviceLockState};
use trail_ios_device_applications::{IosDeviceApplicationContextProvider, IosDeviceApplicationProvider};
use trail_ios_device_contracts::{IosDeviceLaunchedProcess, IosDeviceProcessStart};
use trail_runtime::ApplicationContextObservation;

use super::{IosDeviceSessionConnection, locked};

fn tools_unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "This physical device session has no device tools.")
        .detail("reason", "device_tools_unavailable")
}

impl IosDeviceSessionConnection {
    fn admitted(&self, requiring_unlocked: Option<&str>) -> TrailResult<&Arc<IosDeviceApplicationProvider>> {
        self.require_open()?;
        let applications = self.applications.as_ref().ok_or_else(tools_unavailable)?;
        if let Some(capability) = requiring_unlocked {
            match self.lock_state() {
                DeviceLockState::Unlocked => {}
                DeviceLockState::Unlocking => return Err(TrailError::device_unlocking(capability)),
                DeviceLockState::Locked => return Err(TrailError::device_locked(capability)),
            }
        }
        Ok(applications)
    }

    /// What starting an application waits for: the device unlocked, the way Home finished and an accessibility
    /// connection the application finds as it starts (`IosDeviceRemoteAxSession::renew`).
    async fn ready_to_start(&self, capability: &str) -> TrailResult<&Arc<IosDeviceApplicationProvider>> {
        let applications = self.admitted(Some(capability))?;
        let accessibility = async {
            if let Some(remote_ax) = &self.remote_ax {
                remote_ax.renew().await;
            }
        };
        tokio::join!(self.home_press.settle(self.clock.as_ref()), accessibility);
        Ok(applications)
    }

    fn context_provider(&self) -> TrailResult<&Arc<IosDeviceApplicationContextProvider>> {
        self.require_open()?;
        self.application_context.as_ref().ok_or_else(tools_unavailable)
    }

    fn fire_process_start(&self, application_id: Option<&str>, launched: Option<&IosDeviceLaunchedProcess>) {
        self.activity.fire();
        self.process_starts.fire(IosDeviceProcessStart::new(
            application_id.map(str::to_owned),
            launched.map(|process| process.pid),
            launched.map(|process| process.executable.clone()),
        ));
    }

    fn forget_process(&self, application_id: &str) {
        if let Some(lookup) = &self.process_lookup {
            lookup.forget(application_id);
        }
    }

    /// A cancelled install or reset may already have replaced the bundle on the phone.
    fn installations_changed(&self) {
        if let Some(lookup) = &self.process_lookup {
            lookup.installations_changed();
        }
        *locked(&self.tree_outline) = Default::default();
    }

    /// Launches or activates. Delivered or not, the action may have started a process: the cues go
    /// out either way, also when the caller gives up.
    async fn start_process(&self, application_id: &str, options: Option<&ApplicationLaunchOptions>) -> TrailResult<()> {
        let abandoned = OnDrop::new(|| self.fire_process_start(Some(application_id), None));
        let launched = async {
            match options {
                Some(options) => {
                    self.ready_to_start("launchApplication").await?.launch_application(application_id, options).await
                }
                None => self.ready_to_start("activateApplication").await?.activate_application(application_id).await,
            }
        }
        .await;
        abandoned.disarm();
        self.fire_process_start(Some(application_id), launched.as_ref().ok());
        launched.map(|_| ())
    }
}

#[async_trait]
impl ApplicationConnection for IosDeviceSessionConnection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        self.admitted(None)?.list_installed_applications().await
    }

    async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        self.admitted(None)?.application_icon(application_id).await
    }

    async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>> {
        let _refresh = OnDrop::new(|| self.installations_changed());
        self.admitted(None)?.install_application(bundle).await
    }

    async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        let _activity = OnDrop::new(|| self.activity.fire());
        let _refresh = OnDrop::new(|| self.installations_changed());
        self.admitted(None)?.uninstall_application(application_id).await
    }

    async fn launch_application(&self, application_id: &str, options: ApplicationLaunchOptions) -> TrailResult<()> {
        self.start_process(application_id, Some(&options)).await?;
        if options.relaunch {
            self.forget_process(application_id);
        }
        Ok(())
    }

    async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        self.start_process(application_id, None).await
    }

    async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        let _activity = OnDrop::new(|| self.activity.fire());
        self.admitted(None)?.terminate_application(application_id).await?;
        self.forget_process(application_id);
        Ok(())
    }

    async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        let _activity = OnDrop::new(|| self.activity.fire());
        let _refresh = OnDrop::new(|| self.installations_changed());
        self.admitted(None)?.reset_application(application_id).await
    }

    async fn application_details(
        &self,
        application_id: &str,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        self.admitted(None)?.application_details(application_id, include_data_size).await
    }

    async fn clear_application_data(&self, application_id: &str) -> TrailResult<()> {
        self.admitted(None)?.clear_application_data(application_id).await
    }

    async fn export_application(&self, application_id: &str, directory: &Path) -> TrailResult<Vec<PathBuf>> {
        self.admitted(None)?.export_application(application_id, directory).await
    }

    async fn perform_notification(
        &self,
        operation: &trail_application::NotificationOperation,
    ) -> TrailResult<Option<bool>> {
        use trail_application::NotificationOperation;

        self.require_open()?;
        Err(match operation {
            NotificationOperation::SendPush(_) => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Physical iPhones and iPads require APNs. Use an iOS Simulator to send a simulated push.",
            )
            .detail("capability", "sendPush")
            .detail("reason", "push_requires_simulator"),
            NotificationOperation::OpenNotifications => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Open Notification Center on the iPhone or iPad to check notifications.",
            )
            .detail("capability", "openNotifications"),
        })
    }

    /// The protocol carries no application: http(s) opens in Safari, a custom scheme answers
    /// `invalid_argument`.
    async fn open_application_url(&self, url: &str) -> TrailResult<()> {
        let _cue = OnDrop::new(|| self.fire_process_start(None, None));
        self.ready_to_start("openURL").await?.open_url(url, None).await
    }
}

/// The foreground application is a poll of the device's process list, since the device pushes no
/// foreground event.
#[async_trait]
impl ApplicationContextConnection for IosDeviceSessionConnection {
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        Ok(self.context_provider()?.observe())
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        self.context_provider()?.reconcile().await
    }

    /// The foreground is read on a cadence.
    fn application_context_heartbeat(&self) -> ApplicationContextHeartbeat {
        ApplicationContextHeartbeat::Never
    }

    async fn use_application_context_demand(&self, demand: Arc<ApplicationContextDemand>) {
        if let Some(provider) = &self.application_context {
            provider.use_demand(demand);
        }
    }
}
