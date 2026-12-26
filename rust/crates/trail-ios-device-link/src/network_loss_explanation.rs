use trail_base::TrailResult;
use trail_device::{DiagnosticField, PhysicalDeviceDiagnostic, ReadinessCheck, ReadinessCheckStatus, SafeDiagnostic};

use crate::network_discovery::IosLocalNetworkAccess;
use crate::readiness_checks::IosDeviceReadinessChecks;

/// Says in one sentence why an iPhone on Wi-Fi is not there, from what the direct discovery knows
/// (`IosNetworkDiscovery::last_loss_reason`, `local_network_access`). Pure; the sentence is the
/// descriptor's `device_disconnected` message so the CLI, MCP and the Desktop all read the same
/// text. Trail never asks for root: every fix is a setting or a cable.
pub struct IosNetworkLossExplanation;

impl IosNetworkLossExplanation {
    pub const LOCAL_NETWORK_SETTINGS_PATH: &'static str = "System Settings › Privacy & Security › Local Network";
    #[cfg(target_os = "macos")]
    const HEARTBEAT_REFUSED: &'static str = "The iPhone refused this Mac's heartbeat; reconnect it by cable once.";
    #[cfg(not(target_os = "macos"))]
    const HEARTBEAT_REFUSED: &'static str = "The iPhone refused this computer's heartbeat; reconnect it by cable once.";
    #[cfg(target_os = "macos")]
    const LOCAL_NETWORK_UNKNOWN: &'static str = "macOS has not said yet whether Trail may use the Local Network.";
    #[cfg(not(target_os = "macos"))]
    const LOCAL_NETWORK_UNKNOWN: &'static str = "Trail is not looking for iPhones on the local network yet.";

    /// `None` when there is nothing to add to the plain `device_disconnected` diagnostic.
    pub fn diagnostic(
        reason: Option<&str>,
        local_network_access: Option<IosLocalNetworkAccess>,
    ) -> Option<SafeDiagnostic> {
        let denied = local_network_access == Some(IosLocalNetworkAccess::Denied);
        let mut fields = Vec::new();
        let mut message = None;
        if denied {
            fields.push(DiagnosticField::new("localNetworkAccess", "denied"));
            message = Some(format!(
                "Local Network access is denied for Trail, so it cannot see the iPhone on Wi-Fi. Allow Trail in {}.",
                Self::LOCAL_NETWORK_SETTINGS_PATH
            ));
        }
        if let Some(reason) = reason {
            fields.push(DiagnosticField::new("networkLoss", reason));
            message = message.or_else(|| Some(Self::sentence(reason).to_owned()));
        }
        let code = if denied {
            PhysicalDeviceDiagnostic::LocalNetworkDenied
        } else {
            PhysicalDeviceDiagnostic::DeviceDisconnected
        };
        Some(SafeDiagnostic::new(code.as_str(), message?, fields))
    }

    pub fn sentence(reason: &str) -> &'static str {
        match reason {
            "timeout" => "The iPhone stopped answering on Wi-Fi.",
            "sleepy" => "The iPhone is asleep; wake it or connect the cable.",
            "connection" => "The Wi-Fi connection to the iPhone dropped.",
            "unreachable" => "The iPhone is not reachable on this network.",
            "refused" => Self::HEARTBEAT_REFUSED,
            "unresolved" => "The iPhone advertised itself on Wi-Fi but its address did not resolve.",
            "endpoint" => "The iPhone's Wi-Fi address could not be used.",
            "open" => "Trail could not open a Wi-Fi connection to the iPhone.",
            _ => "The iPhone is not reachable on Wi-Fi.",
        }
    }

    /// The Doctor's `local_network` check: Local Network permission only matters for the Wi-Fi path,
    /// so a denial is `Attention` (the cable still works), never `Blocked`.
    pub fn local_network_check(access: Option<IosLocalNetworkAccess>) -> TrailResult<Option<ReadinessCheck>> {
        let code = IosDeviceReadinessChecks::LOCAL_NETWORK_CODE;
        let check = match access {
            None => return Ok(None),
            Some(IosLocalNetworkAccess::Available) => ReadinessCheck::passed(code, None)?,
            Some(IosLocalNetworkAccess::Unknown) => ReadinessCheck::new(
                code,
                ReadinessCheckStatus::Unknown,
                Some(SafeDiagnostic::new("local_network_unknown", Self::LOCAL_NETWORK_UNKNOWN, Vec::new())),
            )?,
            Some(IosLocalNetworkAccess::Denied) => ReadinessCheck::new(
                code,
                ReadinessCheckStatus::Attention,
                Some(SafeDiagnostic::new(
                    "local_network_denied",
                    format!(
                        "Local Network access is denied for Trail, so iPhones on Wi-Fi are not visible (a cable still works). Allow Trail in {}.",
                        Self::LOCAL_NETWORK_SETTINGS_PATH
                    ),
                    vec![DiagnosticField::new("settings", Self::LOCAL_NETWORK_SETTINGS_PATH)],
                )),
            )?,
        };
        Ok(Some(check))
    }
}
