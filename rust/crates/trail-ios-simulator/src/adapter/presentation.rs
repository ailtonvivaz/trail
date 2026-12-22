use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DevicePresentationProvider, DevicePresentationReceipt};
use trail_ios_frame::{IosDeviceFrameResolver, IosDeviceFrameResolving};
use trail_ios_toolchain::{
    IosSimulatorHostScreenGeometry, IosSimulatorHostScreenGeometryResolving as _, IosSimulatorToolchain,
    SimulatorCommand,
};
use trail_runtime::{DeviceShellFrameProvider, PlatformDeviceFrame};

use super::{IosSimulatorAdapter, device_error, locked};

/// Bounds `open -a Simulator`, which answers at once unless it is stuck.
const PRESENTATION_TIMEOUT: Duration = Duration::from_secs(10);

#[async_trait]
impl DevicePresentationProvider for IosSimulatorAdapter {
    /// Shows this device in Xcode 26's `Simulator.app`, launched on it. Explicit only: Trail never
    /// opens it on its own.
    ///
    /// Xcode 27 dropped Simulator, so there this is a typed refusal: Trail's own mirror is how a
    /// device is watched, and Trail does not open Device Hub in its place, since attaching it
    /// disconnects the legacy HID input surface the device needs.
    async fn present_device(&self, device_id: &DeviceId) -> TrailResult<DevicePresentationReceipt> {
        let device = self.resolve(device_id).await?;
        let toolchain = self
            .toolchain_resolver
            .resolve()
            .map_err(|error| error.trail_error(TrailErrorCode::CapabilityUnavailable))?;
        let application = toolchain.simulator_application_path();
        require_simulator_application(&toolchain, application.exists())?;
        let application = application.to_string_lossy();
        // A launch argument, not UI scripting: Simulator reads the device to show from it.
        let udid = device.device_id.native_identifier();
        let command =
            SimulatorCommand::new("/usr/bin/open", ["-a", application.as_ref(), "--args", "-CurrentDeviceUDID", udid]);
        let result = self.command_executor.run(command, PRESENTATION_TIMEOUT).await?;
        if !result.termination.succeeded() {
            return Err(device_error(
                TrailErrorCode::HostTransportUnavailable,
                "Simulator could not be opened for the iOS Simulator device.",
                device_id,
            )
            .detail("termination", result.termination.to_string()));
        }
        Ok(DevicePresentationReceipt::new(device.device_id))
    }
}

/// Simulator is Xcode 26's; Xcode 27 dropped it, so there showing a device is a typed refusal
/// rather than opening something else.
pub(crate) fn require_simulator_application(toolchain: &IosSimulatorToolchain, exists: bool) -> TrailResult<()> {
    if exists {
        return Ok(());
    }
    let version = &toolchain.xcode_version;
    Err(TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        format!("Simulator was dropped in Xcode 27; the selected Xcode {version} does not ship it."),
    )
    .detail("path", toolchain.simulator_application_path().display().to_string())
    .detail("xcodeVersion", version))
}

#[async_trait]
impl DeviceShellFrameProvider for IosSimulatorAdapter {
    /// The portrait DeviceKit shell of the device type; works for stopped Simulators. One resolver
    /// per device keeps its single-flight lookup and rasterization cache across requests.
    async fn resolve_shell_frame(&self, device_id: &DeviceId) -> TrailResult<Option<PlatformDeviceFrame>> {
        if device_id.namespace() != DeviceNamespace::IosSimulator {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotFound,
                "The device does not belong to the iOS Simulator adapter.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        let udid = device_id.native_identifier();
        let geometry = IosSimulatorHostScreenGeometry::of_device_type(udid).resolve().await?;
        let resolver = locked(&self.shell_frame_resolvers)
            .entry(udid.to_owned())
            .or_insert_with(|| {
                Arc::new(IosDeviceFrameResolver::for_simulator(
                    udid,
                    &self.configuration.xcrun_path,
                    self.command_executor.clone(),
                ))
            })
            .clone();
        resolver.resolve(&geometry).await
    }
}
