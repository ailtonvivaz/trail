//! Getting the platform tools a Mac needs: what is there, what is missing and the job that adds it.

use trail_api as api;
use trail_client_models::{
    DevicePlatform, TrailPlatformSetupJob, TrailPlatformSetupLicenseText, TrailPlatformSetupSnapshot,
    TrailPlatformSetupStart,
};

use super::{Refusal, mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        mapped(send!(self, get_platform_setup))
    }

    pub async fn start_platform_setup(
        &self,
        start: TrailPlatformSetupStart,
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        let request = api::PlatformSetupStartRequest::from(start);
        mapped(send!(self, start_platform_setup, request).job)
    }

    pub async fn remove_platform_component(
        &self,
        platform: DevicePlatform,
        component: String,
        confirm: bool,
    ) -> TrailClientResult<TrailPlatformSetupJob> {
        let request = trail_client_models::platform_component_removal_request(platform, component, confirm);
        mapped(send!(self, remove_platform_component, request).job)
    }

    pub async fn platform_setup_license(
        &self,
        platform: api::DevicePlatform,
        id: &str,
    ) -> TrailClientResult<TrailPlatformSetupLicenseText> {
        let platform = platform.as_str();
        let answer = self.call(|wire| async move { wire.get_platform_setup_license(id, platform).await }).await?;
        Ok(answer.into())
    }

    pub async fn cancel_platform_setup(
        &self,
        platform: api::DevicePlatform,
        component: Option<String>,
    ) -> TrailClientResult<Option<TrailPlatformSetupJob>> {
        let answer = send!(self, cancel_platform_setup, api::PlatformSetupCancelRequest { platform, component });
        answer.job.map(TrailPlatformSetupJob::try_from).transpose().map_err(Refusal::into_client)
    }

    pub async fn detect_platform_setup(&self) -> TrailClientResult<TrailPlatformSetupSnapshot> {
        mapped(send!(self, detect_platform_setup))
    }
}
