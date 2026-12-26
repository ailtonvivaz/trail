//! What quitting does, one document in the daemon.

use trail_api as api;
use trail_client_models::TrailQuitSettings;

use super::send;
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn quit_settings(&self) -> TrailClientResult<TrailQuitSettings> {
        Ok(send!(self, get_quit_settings).into())
    }

    pub async fn change_quit_settings(
        &self,
        keep_in_menu_bar: Option<bool>,
        devices_on_quit: Option<api::QuitDevicesPolicy>,
    ) -> TrailClientResult<TrailQuitSettings> {
        let request = api::QuitSettingsChangeRequest { keep_in_menu_bar, devices_on_quit };
        Ok(send!(self, change_quit_settings, request).into())
    }
}
