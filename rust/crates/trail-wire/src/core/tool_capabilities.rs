//! What the tools of a device can do.

use trail_api as api;
use trail_base::TrailResult;
use trail_tools::{ToolCapabilityId, ToolCapabilityReport, ToolCapabilityStatus};

use crate::core::mapping::{diagnostic, exact_int, same_variants};
use crate::core::metadata::metadata;

same_variants!(fn capability_id(ToolCapabilityId) -> api::ToolCapabilityId {
    Logs, Performance, Accessibility, Location, Permissions, Biometrics, Clipboard, AppData,
    Network, Camera, ScreenReader, Regional, Microphone,
});

same_variants!(fn capability_status(ToolCapabilityStatus) -> api::ToolCapabilityStatus {
    Ready, Degraded, Unavailable,
});

pub fn tool_capabilities(
    source: &ToolCapabilityReport,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ToolCapabilitiesResponse> {
    Ok(api::ToolCapabilitiesResponse {
        provider_id: source.provider_id.clone(),
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        capabilities: source
            .capabilities
            .iter()
            .map(|capability| api::ToolCapabilityAvailability {
                capability_id: capability_id(capability.id),
                status: capability_status(capability.status),
                operations: capability
                    .operations
                    .iter()
                    .map(|operation| api::ToolOperationAvailability {
                        operation_id: operation.id.clone(),
                        status: capability_status(operation.status),
                        diagnostic: operation.diagnostic.as_ref().map(diagnostic),
                    })
                    .collect(),
                diagnostic: capability.diagnostic.as_ref().map(diagnostic),
            })
            .collect(),
        metadata: metadata(correlation_id, version),
    })
}
