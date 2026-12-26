use std::collections::HashMap;

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceObservedState, DevicePlatform, DiagnosticField, HostPlatformConfiguration,
    HostPlatformSetup, HostPlatformSetupReason, HostToolchainEvidence, HostToolchainPayloadSkew, SafeDiagnostic,
};
use trail_ios_toolchain::{
    IosSimulatorDiscoveryParser, IosSimulatorToolchainError, IosSimulatorToolchainResolver, LOG,
    parse_ios_simulator_device_type_names,
};
use trail_logging::LogValue;

use super::{IosSimulatorAdapter, locked};

/// A supported Xcode and a supported macOS are the iOS platform's prerequisites. Their absence (no
/// Xcode selected, an older one, an older macOS) means "not configured"; an active Xcode whose
/// version or SimulatorKit cannot be read is present-but-broken and stays configured, so its own
/// failure surfaces instead of setup guidance.
pub(super) fn host_platform_configuration(resolver: &IosSimulatorToolchainResolver) -> HostPlatformConfiguration {
    let reason = match resolver.resolve() {
        Ok(_) => return HostPlatformConfiguration::Configured,
        Err(
            IosSimulatorToolchainError::DeveloperDirectoryUnavailable
            | IosSimulatorToolchainError::NotAnXcodeInstallation { .. },
        ) => HostPlatformSetupReason::XcodeNotInstalled,
        Err(IosSimulatorToolchainError::XcodeTooOld { .. }) => HostPlatformSetupReason::XcodeUnsupported,
        Err(IosSimulatorToolchainError::MacOsTooOld { .. }) => HostPlatformSetupReason::MacOsUnsupported,
        Err(error) => {
            LOG.debug(
                "iOS toolchain is present but unusable; reporting as configured",
                &[("reason", LogValue::error(&error))],
            );
            return HostPlatformConfiguration::Configured;
        }
    };
    HostPlatformConfiguration::NotConfigured(HostPlatformSetup::new(
        IosSimulatorAdapter::ADAPTER_ID,
        DevicePlatform::Ios,
        reason,
    ))
}

impl IosSimulatorAdapter {
    /// The Xcode this adapter drives and how it was picked, so the probe and the doctor can name
    /// it, plus whether the machine-wide simulator payload is behind it, which is the one way an
    /// Xcode can look healthy while half of what it drives is missing from the guest.
    pub(super) fn toolchain_evidence(&self) -> Option<HostToolchainEvidence> {
        let toolchain = match self.toolchain_resolver.resolve() {
            Ok(toolchain) => toolchain,
            Err(error) => {
                LOG.debug("No Xcode to report as toolchain evidence", &[("reason", LogValue::error(&error))]);
                return None;
            }
        };
        let skew = self.system_resources.skew(&toolchain);
        if let Some(skew) = &skew {
            LOG.debug(
                "The simulator payload is behind the active Xcode",
                &[
                    ("payload", LogValue::private(&skew.installed_version)),
                    ("xcode", LogValue::private(&skew.active_xcode_version)),
                ],
            );
        }
        let (selected_version, selected_path) =
            toolchain.stepped_over.map(|over| (over.version, over.developer_directory.display().to_string())).unzip();
        Some(HostToolchainEvidence {
            selection: toolchain.selection.as_str().to_owned(),
            path: toolchain.developer_directory.display().to_string(),
            version: toolchain.xcode_version,
            build: toolchain.xcode_build_version,
            payload_skew: skew.map(|skew| HostToolchainPayloadSkew {
                installed_version: skew.installed_version,
                repair_command: skew.repair_command,
            }),
            selected_version,
            selected_path,
        })
    }

    pub(super) async fn discover(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        let command = self.simctl(["list", "devices", "--json"]);
        let result = self.command_executor.run(command, self.configuration.discovery_timeout).await?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not list iOS Simulators.")
                .retryable(true)
                .detail("adapterId", Self::ADAPTER_ID));
        }
        let mut devices = IosSimulatorDiscoveryParser::parse(result.standard_output.as_bytes(), self.clock.now())?;
        let names = self.names_of_device_types(&devices).await;
        for device in &mut devices {
            self.enrich_missing_boot_identity(device);
            device.model_name = device.hardware_model.as_ref().and_then(|model| names.get(model).cloned());
        }
        Ok(devices)
    }

    /// The names of the devices' types, reading `simctl list -j devicetypes` only when one of them
    /// was never asked for. A failed read leaves the devices unnamed (clients show the identifier)
    /// and is logged.
    async fn names_of_device_types(&self, devices: &[DeviceDescriptor]) -> HashMap<String, String> {
        let identifiers = || devices.iter().filter_map(|device| device.hardware_model.as_ref());
        {
            let cache = locked(&self.device_type_names);
            if identifiers().all(|identifier| cache.asked.contains(identifier)) {
                return cache.names.clone();
            }
        }
        let read = self.read_device_type_names().await;
        let mut cache = locked(&self.device_type_names);
        // Only a read that succeeded settles the identifiers: a failed one is tried again on the
        // next discovery.
        if let Some(read) = read {
            cache.names.extend(read);
            cache.asked.extend(identifiers().cloned());
        }
        cache.names.clone()
    }

    async fn read_device_type_names(&self) -> Option<HashMap<String, String>> {
        let command = self.simctl(["list", "-j", "devicetypes"]).output_limit_bytes(32 * 1_024 * 1_024);
        let failure = match self.command_executor.run(command, self.configuration.discovery_timeout).await {
            Ok(result) if result.termination.succeeded() => {
                match parse_ios_simulator_device_type_names(result.standard_output.as_bytes()) {
                    Ok(names) => return Some(names),
                    Err(error) => LogValue::error(&error),
                }
            }
            Ok(result) => LogValue::private(result.standard_error),
            Err(error) => LogValue::error(&error),
        };
        LOG.debug("Simulator device type names not read", &[("cause", failure)]);
        None
    }

    fn enrich_missing_boot_identity(&self, device: &mut DeviceDescriptor) {
        if device.observed_state != DeviceObservedState::Started || device.boot_identity.is_some() {
            return;
        }
        match self.boot_identity_resolver.resolve_boot_identity(device) {
            Ok(identity) => {
                device.boot_identity = Some(identity);
                device.diagnostic = None;
            }
            Err(error) => {
                let cause = error.details.iter().find(|detail| detail.key == "cause");
                let cause = cause.map_or(error.code.as_str(), |detail| detail.value.as_str());
                device.diagnostic = Some(SafeDiagnostic::new(
                    "ios_simulator_boot_identity_unavailable",
                    "The iOS Simulator boot instance could not be identified.",
                    vec![
                        DiagnosticField::new("deviceId", device.device_id.as_str()),
                        DiagnosticField::new("cause", cause),
                    ],
                ));
            }
        }
    }

    pub(super) async fn resolve(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        let not_found = |message: &str| {
            TrailError::new(TrailErrorCode::DeviceNotFound, message).detail("deviceId", device_id.as_str())
        };
        if device_id.namespace() != DeviceNamespace::IosSimulator {
            return Err(not_found("The device does not belong to the iOS Simulator adapter."));
        }
        let devices = self.discover().await?;
        devices
            .into_iter()
            .find(|device| device.device_id == *device_id)
            .ok_or_else(|| not_found("The iOS Simulator was not found."))
    }
}
