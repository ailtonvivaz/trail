use super::{ToolSessionContext, TrailToolbox};
use crate::text::trimmed;
use crate::tool_capability_models::{ToolCapabilityAvailability, ToolCapabilityReport, ToolCapabilityStatus};
use std::collections::HashSet;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_session::DeviceSessionAccess;

impl TrailToolbox {
    pub async fn capabilities(&self, access: &DeviceSessionAccess) -> TrailResult<ToolCapabilityReport> {
        let context = ToolSessionContext::new(access);
        let provider = self.provider(&context)?;
        let capabilities = provider.capabilities(&context).await?;
        validate(provider.provider_id(), &capabilities)?;
        Ok(ToolCapabilityReport::new(
            provider.provider_id(),
            context.device_id().clone(),
            context.session_id(),
            context.generation(),
            capabilities,
        ))
    }
}

fn validate(provider_id: &str, capabilities: &[ToolCapabilityAvailability]) -> TrailResult<()> {
    let mut capability_ids = HashSet::new();
    for capability in capabilities {
        let invalid = |message: &str| {
            TrailError::new(TrailErrorCode::InvalidArgument, message)
                .detail("providerId", provider_id)
                .detail("capability", capability.id.as_str())
        };
        if !capability_ids.insert(capability.id) {
            return Err(invalid("Tool provider returned duplicate capability IDs."));
        }
        if capability.operations.is_empty() {
            return Err(
                invalid("Tool provider returned a capability without operations.").detail("field", "operations")
            );
        }

        let mut operation_ids = HashSet::new();
        for operation in &capability.operations {
            let canonical = trimmed(&operation.id);
            if canonical.is_empty() || canonical != operation.id {
                return Err(
                    invalid("Tool provider returned a non-canonical operation ID.").detail("field", "operationId")
                );
            }
            if operation.status != ToolCapabilityStatus::Ready && operation.diagnostic.is_none() {
                return Err(invalid("Non-ready Tool operations must include a diagnostic.")
                    .detail("operationId", &operation.id)
                    .detail("field", "diagnostic"));
            }
            if !operation_ids.insert(operation.id.as_str()) {
                return Err(invalid("Tool provider returned duplicate operation IDs.")
                    .detail("operationId", &operation.id));
            }
        }

        let all = |status| capability.operations.iter().all(|operation| operation.status == status);
        let expected = if all(ToolCapabilityStatus::Ready) {
            ToolCapabilityStatus::Ready
        } else if all(ToolCapabilityStatus::Unavailable) {
            ToolCapabilityStatus::Unavailable
        } else {
            ToolCapabilityStatus::Degraded
        };
        if capability.status != expected {
            return Err(invalid("Tool capability status does not match its operation statuses.")
                .detail("expectedStatus", expected.as_str())
                .detail("actualStatus", capability.status.as_str()));
        }
        if capability.status != ToolCapabilityStatus::Ready && capability.diagnostic.is_none() {
            return Err(
                invalid("Non-ready Tool capabilities must include a diagnostic.").detail("field", "diagnostic")
            );
        }
    }
    Ok(())
}
