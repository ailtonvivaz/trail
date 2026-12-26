//! What a physical iPhone offers of the device-state tools, per capability and operation: a pure
//! function of the RSD services the device lists, so the report is tested without a device and every
//! operation that is not ready says why.
//!
//! - `location`, `performance`: ready with the instruments hub
//!   (`com.apple.instruments.dtservicehub`), which exists only while a developer disk image is
//!   mounted; without it `unavailable` with `ddi_missing`.
//! - `clipboard`: ready with the pasteboard service; `accessibility` settings with the
//!   configuration service (older iOS: `unavailable` with `os_version_unsupported`).
//! - `screenReader`: degraded: VoiceOver state, on/off and all 16 keyboard commands are ready;
//!   cursor move (by point, or by element resolved to its point) is ready only where VoiceOver reads
//!   host touches (iOS 27+; on iOS 26 it is `physical_unsupported`); speech and cursor read are
//!   ready (VoiceOver's log), and so are announcements; the speech stream has no channel.
//! - `regional`: ready, over lockdown (language, region and, unless the device sets it by itself,
//!   time zone).
//! - `permissions`, `biometrics`, `camera`: no channel on real hardware without installing
//!   something on the device or signing: `unavailable` with `physical_unsupported`.

use std::sync::Arc;

use trail_device::{DiagnosticField, PhysicalDeviceDiagnostic};
use trail_ios_device_contracts::{IosDeviceServiceName, IosDeviceStateToolsConnection};
use trail_ios_device_diagnostics::IosDeviceToolsLog;
use trail_logging::LogValue;
use trail_tools::{
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use crate::tool_provider::IosDeviceToolsProvider;

pub struct IosDeviceStateCapabilities;

impl IosDeviceStateCapabilities {
    /// Operation ids of the accessibility capability: the settings slice and the tree slice (remote
    /// AX service, automation view). `hitTest` is the name the simulator's Tools and the toolbox use.
    pub const ACCESSIBILITY_SETTINGS_OPERATIONS: [&str; 3] = ["settings.read", "settings.restore", "settings.set"];
    pub const ACCESSIBILITY_TREE_OPERATIONS: [&str; 2] = ["tree", "hitTest"];

    pub fn report(offered_services: &[String], voice_over_reads_host_touch: bool) -> Vec<ToolCapabilityAvailability> {
        let offered = |name: &str| offered_services.iter().any(|service| service == name);
        let instruments = offered(IosDeviceServiceName::INSTRUMENTS);
        let pasteboard = offered(IosDeviceServiceName::PASTEBOARD);
        let configuration = offered(IosDeviceServiceName::CONFIGURATION);
        let mut accessibility = Self::ACCESSIBILITY_SETTINGS_OPERATIONS.to_vec();
        accessibility.extend(Self::ACCESSIBILITY_TREE_OPERATIONS);
        accessibility.push("restartService");

        let mut report = vec![
            capability(
                ToolCapabilityId::Location,
                instruments,
                &["clear", "current", "set"],
                PhysicalDeviceDiagnostic::DeveloperDiskImageMissing,
                IosDeviceServiceName::INSTRUMENTS,
            ),
            capability(
                ToolCapabilityId::Performance,
                instruments,
                &["sample"],
                PhysicalDeviceDiagnostic::DeveloperDiskImageMissing,
                IosDeviceServiceName::INSTRUMENTS,
            ),
            capability(
                ToolCapabilityId::Clipboard,
                pasteboard,
                &["observe", "read", "write"],
                PhysicalDeviceDiagnostic::OsVersionUnsupported,
                IosDeviceServiceName::PASTEBOARD,
            ),
            // Lockdown only (no tunnel service): ready whenever the Session is.
            ToolCapabilityAvailability::new(
                ToolCapabilityId::Regional,
                ToolCapabilityStatus::Ready,
                ready_operations(&["get", "set"]),
                None,
            ),
            capability(
                ToolCapabilityId::Accessibility,
                configuration,
                &accessibility,
                PhysicalDeviceDiagnostic::OsVersionUnsupported,
                IosDeviceServiceName::CONFIGURATION,
            ),
        ];
        report.push(Self::screen_reader(voice_over_reads_host_touch));
        report.extend(Self::unsupported_on_physical_device());
        report
    }

    /// The capabilities a physical iPhone has no channel for: every operation says why, with the
    /// vocabulary the Simulator's operations use.
    pub fn unsupported_on_physical_device() -> Vec<ToolCapabilityAvailability> {
        let operations: [(ToolCapabilityId, &[&str]); 3] = [
            (ToolCapabilityId::Permissions, &["list", "reset", "set"]),
            (
                ToolCapabilityId::Biometrics,
                &["detect-prompt", "get-enrollment", "match", "non-match", "set-enrollment"],
            ),
            (
                ToolCapabilityId::Camera,
                &[
                    "clear",
                    "codes",
                    "confirm",
                    "describe",
                    "health",
                    "host-cameras",
                    "preview",
                    "release",
                    "restart",
                    "set",
                ],
            ),
        ];
        operations
            .into_iter()
            .map(|(id, names)| {
                let unsupported = PhysicalDeviceDiagnostic::PhysicalUnsupported
                    .diagnostic_with_fields(vec![DiagnosticField::new("capability", id.as_str())]);
                let items = names
                    .iter()
                    .map(|name| {
                        ToolOperationAvailability::new(
                            *name,
                            ToolCapabilityStatus::Unavailable,
                            Some(unsupported.clone()),
                        )
                    })
                    .collect();
                ToolCapabilityAvailability::new(id, ToolCapabilityStatus::Unavailable, items, Some(unsupported))
            })
            .collect()
    }
}

fn ready_operations(operations: &[&str]) -> Vec<ToolOperationAvailability> {
    operations
        .iter()
        .map(|operation| ToolOperationAvailability::new(*operation, ToolCapabilityStatus::Ready, None))
        .collect()
}

fn capability(
    id: ToolCapabilityId,
    available: bool,
    operations: &[&str],
    missing: PhysicalDeviceDiagnostic,
    service: &str,
) -> ToolCapabilityAvailability {
    if available {
        return ToolCapabilityAvailability::new(id, ToolCapabilityStatus::Ready, ready_operations(operations), None);
    }
    let diagnostic = missing.diagnostic_with_fields(vec![
        DiagnosticField::new("capability", id.as_str()),
        DiagnosticField::new("service", service),
    ]);
    let items = operations
        .iter()
        .map(|operation| {
            ToolOperationAvailability::new(*operation, ToolCapabilityStatus::Unavailable, Some(diagnostic.clone()))
        })
        .collect();
    ToolCapabilityAvailability::new(id, ToolCapabilityStatus::Unavailable, items, Some(diagnostic))
}

impl IosDeviceToolsProvider {
    /// The device-state part of the capability report: from the RSD services the Session's
    /// connection lists. A connection that has no device tools reports them all unavailable.
    pub(crate) async fn state_capabilities(&self, context: &ToolSessionContext) -> Vec<ToolCapabilityAvailability> {
        let answer = context
            .access
            .with_platform_connection::<dyn IosDeviceStateToolsConnection, _, _, _>(
                |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                    Ok((connection.offered_services(), connection.voice_over_reads_host_touch()))
                },
            )
            .await;
        let (services, reads_host_touch) = answer.unwrap_or_else(|error| {
            IosDeviceToolsLog::STATE.debug(
                "the device state tools connection is not available for the capability report",
                &[("error", LogValue::error(&error))],
            );
            (Vec::new(), true)
        });
        IosDeviceStateCapabilities::report(&services, reads_host_touch)
    }
}
