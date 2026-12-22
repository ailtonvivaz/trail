use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_tools::{ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability};

use crate::emulator::AndroidEmulatorToolsProvider;

impl AndroidEmulatorToolsProvider {
    pub(crate) fn location_capability(&self) -> ToolCapabilityAvailability {
        let host_unavailable = self.platform.tools.is_none();
        let host_diagnostic = host_unavailable.then(|| self.environment_host_unavailable_diagnostic());
        let clear_diagnostic = SafeDiagnostic::new(
            "android_location_clear_unavailable",
            "Android Emulator does not expose a supported primitive for clearing a simulated location.",
            vec![
                DiagnosticField::new("providerId", self.id()),
                DiagnosticField::new("capability", ToolCapabilityId::Location.as_str()),
                DiagnosticField::new("operation", "clear"),
            ],
        );
        let ready = if host_unavailable { ToolCapabilityStatus::Unavailable } else { ToolCapabilityStatus::Ready };
        let degraded =
            if host_unavailable { ToolCapabilityStatus::Unavailable } else { ToolCapabilityStatus::Degraded };
        let clear = host_diagnostic.clone().unwrap_or(clear_diagnostic);
        ToolCapabilityAvailability::new(
            ToolCapabilityId::Location,
            degraded,
            vec![
                ToolOperationAvailability::new("clear", ToolCapabilityStatus::Unavailable, Some(clear.clone())),
                ToolOperationAvailability::new("current", ready, host_diagnostic.clone()),
                ToolOperationAvailability::new("set", ready, host_diagnostic),
            ],
            Some(clear),
        )
    }
}
