//! Simulated location of an iOS Simulator.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult, shortest_decimal};
use trail_location::{LocationCoordinates, LocationSessionAccess, LocationToolProvider};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{ToolProvider, ToolSessionContext};

use crate::provider::IosSimulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Ios, "location");

#[async_trait]
impl LocationToolProvider for IosSimulatorToolsProvider {
    fn provider_id(&self) -> &str {
        ToolProvider::provider_id(self)
    }

    async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        access: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        let position = format!("{},{}", degrees(coordinates.latitude), degrees(coordinates.longitude));
        let udid = context.device_id().native_identifier();
        self.run_location_command(&["location", udid, "set", &position], "set", &context).await
    }

    async fn clear_location(&self, access: &Arc<dyn LocationSessionAccess>) -> TrailResult<()> {
        let context = ToolSessionContext::of(access)?;
        let udid = context.device_id().native_identifier();
        self.run_location_command(&["location", udid, "clear"], "clear", &context).await
    }
}

/// A coordinate as `simctl location` takes it, always with a decimal part.
fn degrees(value: f64) -> String {
    let text = shortest_decimal(value);
    if text.contains(['.', 'e']) { text } else { format!("{text}.0") }
}

impl IosSimulatorToolsProvider {
    async fn run_location_command(
        &self,
        arguments: &[&str],
        operation: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let device = context.device_id();
        if device.namespace() != self.namespace_of_devices() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator Tools provider cannot serve this device namespace.",
            )
            .detail("providerId", ToolProvider::provider_id(self))
            .detail("expectedNamespace", self.namespace_of_devices().as_str())
            .detail("actualNamespace", device.namespace().as_str()));
        }
        let failed = || {
            TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not change the iOS Simulator location.")
                .retryable(true)
                .detail("deviceId", device.as_str())
        };
        let command = self.xcrun(std::iter::once("simctl").chain(arguments.iter().copied()));
        let result = match self.command_executor.run(command, self.mutation_timeout()).await {
            Ok(result) => result,
            Err(error) => {
                LOG.debug(
                    "A location command did not run to its end",
                    &[
                        ("operation", LogValue::private(operation)),
                        ("deviceId", LogValue::public(device.clone())),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                if error.code == TrailErrorCode::Timeout {
                    return Err(TrailError::new(
                        TrailErrorCode::Timeout,
                        "Changing the iOS Simulator location exceeded its deadline.",
                    )
                    .retryable(true)
                    .detail("deviceId", device.as_str()));
                }
                return Err(failed());
            }
        };
        if !result.termination.succeeded() {
            LOG.debug(
                "A location command returned a native failure",
                &[
                    ("operation", LogValue::private(operation)),
                    ("deviceId", LogValue::public(device.clone())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
            return Err(failed());
        }
        if !result.standard_error.is_empty() {
            LOG.debug(
                "A location command completed with a diagnostic",
                &[
                    ("operation", LogValue::private(operation)),
                    ("deviceId", LogValue::public(device.clone())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
        }
        Ok(())
    }
}
