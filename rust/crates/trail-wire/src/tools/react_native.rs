//! React Native inspection status.

use trail_api as api;
use trail_base::DeviceId;
use trail_react_native::{ReactNativeInspectionState, ReactNativeStatus};

use crate::core::metadata;

same_names!(fn inspection_state(ReactNativeInspectionState) -> api::ReactNativeStatusResponseState {
    Connected, NoMetro, TargetNotFound, AmbiguousTarget, Displaced,
});

pub fn react_native_status(
    status: &ReactNativeStatus,
    device_id: &DeviceId,
    application_id: &str,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::ReactNativeStatusResponse {
    api::ReactNativeStatusResponse {
        device_id: device_id.as_str().to_owned(),
        application_id: application_id.to_owned(),
        state: inspection_state(status.state),
        metro: status.metro.as_ref().map(ToString::to_string),
        target: status
            .target
            .as_ref()
            .map(|target| api::ReactNativeStatusTarget {
                id: target.id.clone(),
                device_name: target.device_name.clone(),
                capabilities: api::ReactNativeTargetCapabilities {
                    supports_multiple_debuggers: target.capabilities.supports_multiple_debuggers,
                    native_page_reloads: target.capabilities.native_page_reloads,
                },
                react_native_version: target.react_native_version.clone(),
            }),
        metadata: metadata(correlation_id, version),
    }
}
