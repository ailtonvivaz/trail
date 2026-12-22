//! Whether the host has the toolchain a platform adapter needs at all.
//!
//! Neither iOS nor Android is mandatory. An absent toolchain is an informational setup fact, never
//! degradation. A toolchain that is present but fails stays a discovery/readiness failure. Adapters
//! decide from resolution evidence (paths, versions), never from a generic error code.

use serde::{Deserialize, Serialize};
use trail_base::DevicePlatform;

use crate::{DiagnosticField, SafeDiagnostic};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum HostPlatformConfiguration {
    Configured,
    NotConfigured(HostPlatformSetup),
}

string_enum! {
    /// Stable reason codes for an absent toolchain.
    pub enum HostPlatformSetupReason {
        /// No full Xcode selected (none installed, or only Command Line Tools).
        XcodeNotInstalled = "xcode_not_installed",
        /// An Xcode older than the supported major is selected.
        XcodeUnsupported = "xcode_unsupported",
        /// The host macOS is older than the iOS Simulator adapter requires.
        MacOsUnsupported = "macos_unsupported",
        /// No adb/emulator was found through ANDROID_HOME, ANDROID_SDK_ROOT or PATH.
        AndroidSdkNotFound = "android_sdk_not_found",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct HostPlatformSetup {
    #[serde(rename = "adapterID")]
    pub adapter_id: String,
    pub platform: DevicePlatform,
    pub reason: HostPlatformSetupReason,
}

impl HostPlatformSetup {
    pub fn new(
        adapter_id: impl Into<String>,
        platform: DevicePlatform,
        reason: HostPlatformSetupReason,
    ) -> Self {
        Self {
            adapter_id: adapter_id.into(),
            platform,
            reason,
        }
    }

    pub fn diagnostic(&self) -> SafeDiagnostic {
        SafeDiagnostic::new(
            "host_platform_not_configured",
            "This host platform's toolchain is not installed; the platform is optional.",
            vec![
                DiagnosticField::new("adapterId", &self.adapter_id),
                DiagnosticField::new("platform", self.platform.as_str()),
                DiagnosticField::new("reason", self.reason.as_str()),
            ],
        )
    }
}
