use trail_api as api;
use trail_instance::{Instance, InstanceState};

use super::{device_platform_wire, metadata};

pub fn app_instance(value: Instance) -> api::AppInstance {
    api::AppInstance {
        platform: device_platform_wire(value.device_id.namespace().platform()),
        device_id: value.device_id.to_string(),
        application_id: value.application_id,
        engine: value.engine,
        version: value.version,
        operations: value.operations,
        state: match value.state {
            InstanceState::Ready => api::AppInstanceState::Ready,
            InstanceState::Discarding => api::AppInstanceState::Discarding,
            InstanceState::CleanupRequired => api::AppInstanceState::CleanupRequired,
        },
    }
}

pub fn instances_response(
    instances: Vec<Instance>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::AppInstancesResponse {
    api::AppInstancesResponse {
        instances: instances.into_iter().map(app_instance).collect(),
        metadata: metadata(correlation_id, version),
    }
}
