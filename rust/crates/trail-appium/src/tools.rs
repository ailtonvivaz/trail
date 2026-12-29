//! What the tools answer for a device an Appium server provides: its screen is read, the rest is
//! not offered.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Capabilities, DeviceNamespace, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_tools::{
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolProvider,
    ToolSessionContext,
};

/// One provider per namespace.
pub fn tool_providers() -> Vec<Arc<dyn ToolProvider>> {
    DeviceNamespace::APPIUM.into_iter().map(|namespace| Arc::new(AppiumToolProvider { namespace }) as _).collect()
}

struct AppiumToolProvider {
    namespace: DeviceNamespace,
}

impl Capabilities for AppiumToolProvider {}

#[async_trait]
impl ToolProvider for AppiumToolProvider {
    fn provider_id(&self) -> &str {
        self.namespace.as_str()
    }

    fn namespace(&self) -> DeviceNamespace {
        self.namespace
    }

    async fn capabilities(&self, _: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        Ok(ToolCapabilityId::ALL.into_iter().map(availability).collect())
    }
}

fn availability(id: ToolCapabilityId) -> ToolCapabilityAvailability {
    if id == ToolCapabilityId::Accessibility {
        let ready = ToolCapabilityStatus::Ready;
        let tree = vec![ToolOperationAvailability::new("tree", ready, None)];
        return ToolCapabilityAvailability::new(id, ready, tree, None);
    }
    let unavailable = ToolCapabilityStatus::Unavailable;
    let why = SafeDiagnostic::new(
        "appium_unavailable",
        "Trail does not offer this on a device an Appium server provides.",
        Vec::<DiagnosticField>::new(),
    );
    let operations = vec![ToolOperationAvailability::new("use", unavailable, Some(why.clone()))];
    ToolCapabilityAvailability::new(id, unavailable, operations, Some(why))
}
