//! What a platform does with applications.

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_runtime::DeviceSessionConnection;

use super::application_icon::ApplicationIcon;
use super::application_models::{ApplicationDetails, ApplicationLaunchOptions, InstalledApplication};

#[async_trait]
pub trait ApplicationConnection: DeviceSessionConnection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>>;
    async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon>;
    /// Returns the installed application's identifier when the platform can read it from the
    /// artifact; `None` when it cannot.
    async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>>;
    async fn uninstall_application(&self, application_id: &str) -> TrailResult<()>;
    async fn launch_application(&self, application_id: &str, options: ApplicationLaunchOptions) -> TrailResult<()>;
    async fn activate_application(&self, application_id: &str) -> TrailResult<()>;
    async fn terminate_application(&self, application_id: &str) -> TrailResult<()>;
    async fn reset_application(&self, application_id: &str) -> TrailResult<()>;
    /// Reads one app's details; the data size only when `include_data_size` (it walks the data).
    async fn application_details(
        &self,
        application_id: &str,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails>;
    /// Quits the app and erases its data; it stays installed and is not opened.
    async fn clear_application_data(&self, application_id: &str) -> TrailResult<()>;
    /// Copies the installed app into `directory` on this computer and returns the files written.
    async fn export_application(&self, application_id: &str, directory: &Path) -> TrailResult<Vec<PathBuf>>;
    async fn open_application_url(&self, url: &str) -> TrailResult<()>;
    /// Returns the app's notification permission when the platform can report it.
    async fn perform_notification(&self, _operation: &crate::NotificationOperation) -> TrailResult<Option<bool>> {
        Err(trail_base::TrailError::new(
            trail_base::TrailErrorCode::CapabilityUnavailable,
            "This device does not support notification operations. Use an iOS Simulator or an Android test device.",
        ))
    }
    /// Whether the app is installed, listed or not: iOS leaves system apps off the home screen
    /// out of the list, and they stay selectable.
    async fn is_application_installed(&self, application_id: &str) -> TrailResult<bool> {
        Ok(self
            .list_installed_applications()
            .await?
            .iter()
            .any(|application| application.application_id == application_id))
    }
}
