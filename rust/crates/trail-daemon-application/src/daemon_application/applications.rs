//! The applications on a device.

use std::path::Path;

use trail_application::{ApplicationDetails, ApplicationExport, ApplicationList, ApplicationOperationReceipt};
use trail_base::{DeviceId, TrailResult};
use trail_daemon_runtime::{DaemonApplicationContextObservation, DaemonApplicationOperation};
use trail_daemon_services::{DaemonApplicationIconAsset, DaemonApplicationIconDescriptorResult};
use trail_runtime::SessionOwnerRequest;
use trail_wire::DaemonApplicationContextResult;

use super::DaemonApplication;

impl DaemonApplication {
    pub async fn list_applications(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ApplicationList> {
        self.require_admission()?;
        self.runtime.list_applications(device_id, owner).await
    }

    pub async fn application_context(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonApplicationContextResult> {
        self.require_admission()?;
        self.runtime.application_context(device_id, owner).await
    }

    /// The context now and after each change; the lease ends with the observation.
    pub async fn observe_application_context(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonApplicationContextObservation> {
        self.require_admission()?;
        self.runtime.observe_application_context(device_id, owner).await
    }

    pub async fn application_icon(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        revision_hint: Option<&str>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonApplicationIconDescriptorResult> {
        self.require_admission()?;
        let icon = self.runtime.application_icon(device_id, application_id, owner).await?;
        Ok(self.application_icons.cache(&icon, revision_hint))
    }

    /// Reads the icon cache only: it neither opens a Session nor asks the device.
    pub fn application_icon_asset(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        revision: &str,
        sha256: &str,
    ) -> TrailResult<DaemonApplicationIconAsset> {
        self.require_admission()?;
        self.application_icons.asset(device_id, application_id, revision, sha256)
    }

    pub async fn application_details(
        &self,
        device_id: &DeviceId,
        application_id: Option<&str>,
        include_data_size: bool,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ApplicationDetails> {
        self.require_admission()?;
        self.runtime.application_details(device_id, application_id, include_data_size, owner).await
    }

    pub async fn export_application(
        &self,
        device_id: &DeviceId,
        application_id: Option<&str>,
        destination: &Path,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ApplicationExport> {
        self.require_admission()?;
        self.runtime.export_application(device_id, application_id, destination, owner).await
    }

    pub async fn perform_notification(
        &self,
        device_id: &DeviceId,
        operation: trail_application::NotificationOperation,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Option<bool>> {
        self.require_admission()?;
        self.runtime.perform_notification(device_id, operation, owner).await
    }

    pub async fn perform_application_operation(
        &self,
        device_id: &DeviceId,
        operation: &DaemonApplicationOperation,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ApplicationOperationReceipt> {
        self.require_admission()?;
        let perform = self.runtime.perform_application_operation(device_id, operation, owner);
        use DaemonApplicationOperation as Operation;
        match operation {
            Operation::Terminate(application) | Operation::Reset(application) | Operation::ClearData(application) => {
                self.crashes.expecting_exit(device_id, application.as_deref(), perform).await
            }
            Operation::Uninstall(application) => {
                self.crashes.expecting_exit(device_id, Some(application), perform).await
            }
            Operation::Launch(application, options) if options.relaunch => {
                self.crashes.expecting_exit(device_id, application.as_deref(), perform).await
            }
            Operation::Install(_) => self.crashes.expecting_exit(device_id, None, perform).await,
            Operation::Activate(application) => {
                let scope = || self.runtime.application_scope(application.clone(), device_id, owner);
                self.crashes.guard(device_id, scope, true, perform).await
            }
            Operation::Select(_) | Operation::Launch(..) | Operation::OpenUrl(_) => perform.await,
        }
    }
}
