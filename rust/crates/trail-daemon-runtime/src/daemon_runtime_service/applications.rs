//! The applications on a device and what a client does to them.

use std::path::{Path, PathBuf};

use trail_application::{
    ApplicationContextSnapshot, ApplicationDetails, ApplicationExport, ApplicationLaunchOptions, ApplicationList,
    ApplicationOperationReceipt,
};
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_daemon_services::DaemonApplicationIconResult;
use trail_runtime::SessionOwnerRequest;
use trail_wire::DaemonApplicationContextResult;

use super::DaemonRuntimeService;

#[derive(Debug, Clone, PartialEq)]
pub enum DaemonApplicationOperation {
    Select(String),
    Install(PathBuf),
    Uninstall(String),
    Launch(Option<String>, ApplicationLaunchOptions),
    Activate(Option<String>),
    Terminate(Option<String>),
    Reset(Option<String>),
    ClearData(Option<String>),
    OpenUrl(String),
}

/// The application context of a Session held open while it is observed.
pub struct DaemonApplicationContextObservation {
    pub initial: DaemonApplicationContextResult,
    /// The context after each change. The Session is released when this is dropped or ends.
    pub updates: EventStream<ApplicationContextSnapshot>,
}

impl DaemonRuntimeService {
    /// The application a call acts on: the one it names, else the one its client selected.
    pub fn application_scope(
        &self,
        explicit: Option<String>,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> Option<String> {
        explicit.or_else(|| self.runtime.selected_application_id(device_id, owner))
    }

    pub async fn list_applications(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ApplicationList> {
        self.read(device_id, owner, |access| async move { access.list_applications().await }).await
    }

    pub async fn application_context(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonApplicationContextResult> {
        self.read(device_id, owner, |access| async move {
            let snapshot = access.application_context_snapshot()?;
            Ok(DaemonApplicationContextResult {
                device_id: access.device_id().clone(),
                session_id: access.session_id().to_owned(),
                session_generation: access.generation(),
                snapshot,
            })
        })
        .await
    }

    pub async fn observe_application_context(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonApplicationContextObservation> {
        let handle = self.runtime.open_session(device_id, owner).await?;
        let access = handle.access().clone();
        let changes = access.observe_application_context()?;
        let initial = DaemonApplicationContextResult {
            device_id: access.device_id().clone(),
            session_id: access.session_id().to_owned(),
            session_generation: access.generation(),
            snapshot: access.application_context_snapshot()?,
        };
        let updates = self.session_signals.relay(device_id, handle, changes);
        Ok(DaemonApplicationContextObservation { initial, updates })
    }

    pub async fn application_icon(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonApplicationIconResult> {
        self.read(device_id, owner, |access| async move {
            Ok(DaemonApplicationIconResult {
                icon: access.application_icon(application_id).await?,
                device_id: access.device_id().clone(),
                session_id: access.session_id().to_owned(),
                generation: access.generation(),
            })
        })
        .await
    }

    pub async fn application_details(
        &self,
        device_id: &DeviceId,
        application_id: Option<&str>,
        include_data_size: bool,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ApplicationDetails> {
        self.read(device_id, owner, |access| async move {
            access.application_details(application_id, include_data_size).await
        })
        .await
    }

    pub async fn export_application(
        &self,
        device_id: &DeviceId,
        application_id: Option<&str>,
        destination: &Path,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ApplicationExport> {
        self.change(
            device_id,
            owner,
            |access| async move { access.export_application(application_id, destination).await },
        )
        .await
    }

    pub async fn perform_notification(
        &self,
        device_id: &DeviceId,
        operation: trail_application::NotificationOperation,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Option<bool>> {
        self.change(device_id, owner, |access| {
            let operation = operation.clone();
            async move { access.perform_notification(operation).await }
        })
        .await
    }

    pub async fn perform_application_operation(
        &self,
        device_id: &DeviceId,
        operation: &DaemonApplicationOperation,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ApplicationOperationReceipt> {
        use DaemonApplicationOperation as Operation;
        self.change(device_id, owner, |access| async move {
            match operation {
                Operation::Select(id) => access.select_application(id).await,
                Operation::Install(bundle) => access.install_application(bundle).await,
                Operation::Uninstall(id) => access.uninstall_application(id).await,
                Operation::Launch(id, options) => access.launch_application(id.as_deref(), options.clone()).await,
                Operation::Activate(id) => access.activate_application(id.as_deref()).await,
                Operation::Terminate(id) => access.terminate_application(id.as_deref()).await,
                Operation::Reset(id) => access.reset_application(id.as_deref()).await,
                Operation::ClearData(id) => access.clear_application_data(id.as_deref()).await,
                Operation::OpenUrl(url) => access.open_url(url).await,
            }
        })
        .await
    }
}
