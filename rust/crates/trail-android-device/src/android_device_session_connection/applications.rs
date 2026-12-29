//! The applications of a physical device, and the application context.

use std::path::{Path, PathBuf};
use std::sync::{Arc, PoisonError};

use async_trait::async_trait;
use trail_application::{
    ApplicationConnection, ApplicationContextConnection, ApplicationContextObservationStream, ApplicationDetails,
    ApplicationIcon, ApplicationLaunchOptions, InstalledApplication,
};
use trail_base::{CapabilityRequest, TrailResult};
use trail_runtime::{ApplicationContextObservation, ConfirmableEffect, ConfirmationRequest};

use super::AndroidDeviceSessionConnection;

impl AndroidDeviceSessionConnection {
    pub(super) fn offer_application_capabilities(self: &Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn ApplicationConnection>(|| self.clone())
            .offer::<dyn ApplicationContextConnection>(|| self.clone());
    }

    /// The person's data on a physical device is real: erasing it needs their yes, once per
    /// application and Session.
    async fn confirm_erasure(
        &self,
        effect: ConfirmableEffect,
        application_id: &str,
        summary: String,
    ) -> TrailResult<()> {
        let request = ConfirmationRequest::new(effect, summary).about(application_id);
        let context = self.session_context.lock().unwrap_or_else(PoisonError::into_inner).clone();
        match context {
            Some(context) => (context.require_confirmation)(request).await,
            None => Err(request.required_error()),
        }
    }

    async fn confirm_data_erasure(&self, application_id: &str) -> TrailResult<()> {
        self.confirm_erasure(
            ConfirmableEffect::APPLICATION_RESET,
            application_id,
            format!("Erases the data of {application_id} on this Android device."),
        )
        .await
    }
}

#[async_trait]
impl ApplicationConnection for AndroidDeviceSessionConnection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        self.admitted(self.application_provider.list_installed_applications()).await
    }

    async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        self.admitted(self.application_provider.application_icon(application_id)).await
    }

    async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>> {
        self.admitted(self.application_provider.install_application(bundle)).await
    }

    async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        self.confirm_erasure(
            ConfirmableEffect::APPLICATION_UNINSTALL,
            application_id,
            format!("Uninstalls {application_id} from this Android device, with its data."),
        )
        .await?;
        self.admitted(self.application_provider.uninstall_application(application_id)).await
    }

    async fn launch_application(&self, application_id: &str, options: ApplicationLaunchOptions) -> TrailResult<()> {
        self.admitted_unlocked(
            "launchApplication",
            self.application_provider.launch_application(application_id, &options),
        )
        .await
    }

    async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        self.admitted_unlocked("activateApplication", self.application_provider.activate_application(application_id))
            .await
    }

    async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        self.admitted(self.application_provider.terminate_application(application_id)).await
    }

    async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        self.confirm_data_erasure(application_id).await?;
        self.admitted_unlocked("resetApplication", self.application_provider.reset_application(application_id)).await
    }

    async fn application_details(
        &self,
        application_id: &str,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        self.admitted(self.application_provider.application_details(application_id, include_data_size)).await
    }

    async fn clear_application_data(&self, application_id: &str) -> TrailResult<()> {
        self.confirm_data_erasure(application_id).await?;
        self.admitted(self.application_provider.clear_application_data(application_id)).await
    }

    async fn export_application(&self, application_id: &str, directory: &Path) -> TrailResult<Vec<PathBuf>> {
        self.admitted(self.application_provider.export_application(application_id, directory)).await
    }

    async fn perform_notification(
        &self,
        operation: &trail_application::NotificationOperation,
    ) -> TrailResult<Option<bool>> {
        self.admitted_unlocked("notifications", self.application_provider.perform_notification(operation)).await
    }

    async fn open_application_url(&self, url: &str) -> TrailResult<()> {
        self.admitted_unlocked("openURL", self.application_provider.open_url(url)).await
    }
}

#[async_trait]
impl ApplicationContextConnection for AndroidDeviceSessionConnection {
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        self.admitted(async { self.application_context_provider.observe() }).await
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        self.admitted(self.application_context_provider.reconcile()).await
    }
}
