mod artifact_reader;
mod context_provider;
mod fake_services;
mod host_install;
mod open_url;
mod provider;
mod provisioning;

use trail_base::{DeviceId, DeviceNamespace, TrailError};

pub(crate) fn device_id(udid: &str) -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, udid).unwrap()
}

pub(crate) fn reason(error: &TrailError) -> Option<&str> {
    error.detail_value("reason")
}
