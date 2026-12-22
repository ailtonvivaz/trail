//! adb for the tools that observe: logs, performance and React Native.

use trail_android::command::{CommandErrorKind, CommandResult};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability};

use super::{AndroidToolsBacking, AndroidToolsPlatform};

pub(crate) static LOG: Logger = Logger::new(Area::Android, "observability");

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    pub fn observability_capabilities(&self) -> Vec<ToolCapabilityAvailability> {
        let unavailable = self.adb_executable_path.is_none();
        let status = if unavailable { ToolCapabilityStatus::Unavailable } else { ToolCapabilityStatus::Ready };
        let diagnostic = unavailable.then(|| self.observability_unavailable_diagnostic());
        let operations = |ids: &[&str]| {
            ids.iter().map(|id| ToolOperationAvailability::new(*id, status, diagnostic.clone())).collect()
        };
        vec![
            ToolCapabilityAvailability::new(
                ToolCapabilityId::Logs,
                status,
                operations(&["backfill", "follow"]),
                diagnostic.clone(),
            ),
            ToolCapabilityAvailability::new(
                ToolCapabilityId::Performance,
                status,
                operations(&["sample"]),
                diagnostic.clone(),
            ),
        ]
    }

    pub(crate) async fn run_observability_adb(
        &self,
        arguments: Vec<String>,
        operation: &str,
        device_id: &DeviceId,
        output_limit_bytes: usize,
    ) -> TrailResult<CommandResult> {
        let Some(adb) = &self.adb_executable_path else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "ADB is unavailable for this Android Tool operation.",
            )
            .detail("providerId", self.id())
            .detail("deviceId", device_id.as_str())
            .detail("operation", operation)
            .cause(TrailErrorCode::HostTransportUnavailable));
        };
        match self.run_command(adb, arguments, output_limit_bytes).await {
            Ok(result) => Ok(result),
            Err(error) => {
                LOG.debug(
                    "Android observability command execution failed.",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("operation", LogValue::private(operation)),
                        ("error.code", LogValue::private(error.code())),
                    ],
                );
                if error.kind == CommandErrorKind::TimedOut {
                    return Err(TrailError::new(
                        TrailErrorCode::Timeout,
                        "The Android Tool operation exceeded its deadline.",
                    )
                    .retryable(true)
                    .detail("deviceId", device_id.as_str())
                    .detail("operation", operation));
                }
                Err(Self::native_observability_failure(operation, device_id))
            }
        }
    }

    pub(crate) fn native_observability_failure(operation: &str, device_id: &DeviceId) -> TrailError {
        TrailError::new(TrailErrorCode::HostTransportUnavailable, "An Android Tool command could not be completed.")
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("operation", operation)
    }

    fn observability_unavailable_diagnostic(&self) -> SafeDiagnostic {
        self.host_tool_diagnostic.clone().unwrap_or_else(|| {
            SafeDiagnostic::new(
                "android_adb_unavailable",
                "ADB is unavailable for Android observability Tools.",
                vec![DiagnosticField::new("providerId", self.id())],
            )
        })
    }
}
