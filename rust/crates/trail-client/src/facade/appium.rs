//! The saved Appium servers and devices.

use trail_api as api;

use super::{mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn appium_servers(&self) -> TrailClientResult<api::AppiumServersResponse> {
        mapped(send!(self, list_appium_servers))
    }

    pub async fn add_appium_server(
        &self,
        request: api::AddAppiumServerRequest,
    ) -> TrailClientResult<api::AppiumServersResponse> {
        mapped(send!(self, add_appium_server, request))
    }

    pub async fn remove_appium_server(&self, name: &str) -> TrailClientResult<api::AppiumServersResponse> {
        mapped(send!(self, remove_appium_server, api::AppiumServerRequest { name: name.to_owned() }))
    }

    pub async fn check_appium_server(&self, name: &str) -> TrailClientResult<api::AppiumServerCheckResponse> {
        mapped(send!(self, check_appium_server, api::AppiumServerRequest { name: name.to_owned() }))
    }

    pub async fn appium_devices(&self) -> TrailClientResult<api::AppiumDevicesResponse> {
        mapped(send!(self, list_appium_devices))
    }

    pub async fn add_appium_device(
        &self,
        request: api::AddAppiumDeviceRequest,
    ) -> TrailClientResult<api::AppiumDevicesResponse> {
        mapped(send!(self, add_appium_device, request))
    }

    /// `device` is any selector of a saved device.
    pub async fn remove_appium_device(&self, device: &str) -> TrailClientResult<api::AppiumDevicesResponse> {
        mapped(send!(self, remove_appium_device, api::AppiumDeviceRequest { device_id: device.to_owned() }))
    }
}
