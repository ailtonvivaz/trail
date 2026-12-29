//! Apps through the driver's commands. A farm has no way to take a file from this computer.

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_application::{
    ApplicationConnection, ApplicationDetails, ApplicationIcon, ApplicationLaunchOptions, InstalledApplication,
};
use trail_base::{DeviceEnvironment, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{ConfirmableEffect, ConfirmationRequest, SessionComponentFailure};

use crate::commands::Call;
use crate::connection::AppiumConnection;
use crate::failure::{Effect, unavailable};

impl AppiumConnection {
    /// The argument that names an app: drivers call it differently.
    fn app(&self, application_id: &str) -> Value {
        if self.is_ios() { json!({ "bundleId": application_id }) } else { json!({ "appId": application_id }) }
    }

    /// The driver's command and, on Android, the older route servers still have.
    fn app_command(&self, command: &str, legacy: &str, application_id: &str) -> Vec<Call> {
        let mut forms = vec![Call::mobile(command, self.app(application_id))];
        if !self.is_ios() {
            forms.push(Call::post(format!("appium/device/{legacy}"), self.app(application_id)));
        }
        forms
    }

    async fn activate(&self, application_id: &str) -> TrailResult<()> {
        let forms = self.app_command("activateApp", "activate_app", application_id);
        self.session.run("app activation", Effect::Change, forms).await.map(drop)
    }

    async fn terminate(&self, application_id: &str) -> TrailResult<()> {
        let forms = self.app_command("terminateApp", "terminate_app", application_id);
        self.session.run("app termination", Effect::Change, forms).await.map(drop)
    }

    async fn confirm_data_erasure(&self, application_id: &str) -> TrailResult<()> {
        // A phone plugged into this computer is the person's own, even when a server here drives it.
        let environment = self.session.device_id.namespace().environment();
        if environment != DeviceEnvironment::Physical || !self.session.client.on_this_computer {
            return Ok(());
        }
        let request = ConfirmationRequest::new(
            ConfirmableEffect::APPLICATION_RESET,
            format!("Erases the data of {application_id} on this device."),
        )
        .about(application_id);
        match self.session_context() {
            Some(context) => (context.require_confirmation)(request).await,
            None => Err(request.required_error()),
        }
    }
}

#[async_trait]
impl ApplicationConnection for AppiumConnection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        Err(unavailable("app list"))
    }

    async fn application_icon(&self, _: &str) -> TrailResult<ApplicationIcon> {
        Err(unavailable("app icon"))
    }

    async fn install_application(&self, _: &Path) -> TrailResult<Option<String>> {
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Trail cannot install a file on this device. Upload the app to your server or provider and save the \
             device again with the address it gives.",
        )
        .detail("capability", "app installation")
        .generation_intact())
    }

    async fn uninstall_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("app removal"))
    }

    async fn launch_application(&self, application_id: &str, options: ApplicationLaunchOptions) -> TrailResult<()> {
        self.require_open()?;
        if !options.arguments.is_empty() && !self.is_ios() {
            return Err(unavailable("launch arguments"));
        }
        let _command = self.session.command()?;
        if options.relaunch {
            self.terminate(application_id).await?;
        }
        if options.arguments.is_empty() {
            self.activate(application_id).await?;
        } else {
            let arguments = json!({ "bundleId": application_id, "arguments": options.arguments });
            let forms = vec![Call::mobile("launchApp", arguments)];
            self.session.run("app launch", Effect::Change, forms).await?;
        }
        self.refresh_front().await;
        Ok(())
    }

    async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_open()?;
        let _command = self.session.command()?;
        self.activate(application_id).await?;
        self.refresh_front().await;
        Ok(())
    }

    async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_open()?;
        let _command = self.session.command()?;
        self.terminate(application_id).await?;
        self.refresh_front().await;
        Ok(())
    }

    async fn reset_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("app reset"))
    }

    async fn application_details(&self, _: &str, _: bool) -> TrailResult<ApplicationDetails> {
        Err(unavailable("app details"))
    }

    async fn clear_application_data(&self, application_id: &str) -> TrailResult<()> {
        self.require_open()?;
        if self.is_ios() {
            return Err(unavailable("clearing app data"));
        }
        self.confirm_data_erasure(application_id).await?;
        let _command = self.session.command()?;
        let forms = vec![Call::mobile("clearApp", self.app(application_id))];
        self.session.run("clearing app data", Effect::Change, forms).await?;
        self.refresh_front().await;
        Ok(())
    }

    async fn export_application(&self, _: &str, _: &Path) -> TrailResult<Vec<PathBuf>> {
        Err(unavailable("app export"))
    }

    async fn open_application_url(&self, url: &str) -> TrailResult<()> {
        self.require_open()?;
        let _command = self.session.command()?;
        let forms = vec![Call::mobile("deepLink", json!({ "url": url })), Call::post("url", json!({ "url": url }))];
        self.session.run("opening a link", Effect::Change, forms).await?;
        self.refresh_front().await;
        Ok(())
    }

    async fn is_application_installed(&self, application_id: &str) -> TrailResult<bool> {
        self.require_open()?;
        let _command = self.session.command()?;
        let mut forms = vec![Call::mobile("isAppInstalled", self.app(application_id))];
        if !self.is_ios() {
            forms.push(Call::post("appium/device/app_installed", self.app(application_id)));
        }
        let answer = self.session.run("app lookup", Effect::Read, forms).await?;
        Ok(answer.as_bool().unwrap_or(false))
    }
}
