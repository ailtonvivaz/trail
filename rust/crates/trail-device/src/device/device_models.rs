//! What a device is: its platform and environment, how the host reaches it, what was observed about
//! it and the discovery result that lists it.

use std::cmp::Ordering;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceEnvironment, DeviceId, DevicePlatform, TrailError, TrailErrorCode, TrailResult};

use crate::HostPlatformSetup;

/// The order platforms are listed in.
pub(crate) fn platform_order(platform: DevicePlatform) -> u8 {
    match platform {
        DevicePlatform::Ios => 0,
        DevicePlatform::Android => 1,
    }
}

pub(crate) fn environment_order(environment: DeviceEnvironment) -> u8 {
    match environment {
        DeviceEnvironment::Simulator => 0,
        DeviceEnvironment::Emulator => 1,
        DeviceEnvironment::Physical => 2,
        DeviceEnvironment::Instance => 3,
    }
}

string_enum! {
    /// How the host currently reaches a physical device. A transport is an attribute of the
    /// connection, never part of the device's identity.
    pub enum DeviceTransport {
        Usb = "usb",
        Network = "network",
    }
}

// Declaration order is the canonical order: USB first.
impl Ord for DeviceTransport {
    fn cmp(&self, other: &Self) -> Ordering {
        (*self as u8).cmp(&(*other as u8))
    }
}

impl PartialOrd for DeviceTransport {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// The observed connection of a physical device: every transport it is reachable through, the one
/// Trail uses, and the hardware model the device reports.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", try_from = "PhysicalDeviceConnectionFields")]
#[non_exhaustive]
pub struct PhysicalDeviceConnection {
    /// Distinct transports in canonical order (USB first).
    pub transports: Vec<DeviceTransport>,
    pub active_transport: DeviceTransport,
    /// Hardware model as the platform reports it, e.g. `iPhone18,1` or `Pixel 10`.
    pub hardware_model: String,
    /// Whether the Wi-Fi connection is set up for this host: an iPhone's lockdown switches are on,
    /// an Android has a network route; `None` when it is not known (yet).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wireless_set_up: Option<bool>,
    /// The device's IP address on the network, from usbmuxd's network entry; `None` when it is not
    /// reachable over the network or the platform gives none. A client uses it to tell which listed
    /// device is the one it runs on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network_address: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PhysicalDeviceConnectionFields {
    transports: Vec<DeviceTransport>,
    active_transport: DeviceTransport,
    hardware_model: String,
    wireless_set_up: Option<bool>,
    network_address: Option<String>,
}

impl TryFrom<PhysicalDeviceConnectionFields> for PhysicalDeviceConnection {
    type Error = String;

    fn try_from(fields: PhysicalDeviceConnectionFields) -> Result<Self, String> {
        Self::new(
            fields.transports,
            fields.active_transport,
            fields.hardware_model,
            fields.wireless_set_up,
            fields.network_address,
        )
        .map_err(|error| error.message)
    }
}

impl PhysicalDeviceConnection {
    pub fn new(
        transports: impl IntoIterator<Item = DeviceTransport>,
        active_transport: DeviceTransport,
        hardware_model: impl Into<String>,
        wireless_set_up: Option<bool>,
        network_address: Option<String>,
    ) -> TrailResult<Self> {
        let mut canonical: Vec<DeviceTransport> = transports.into_iter().collect();
        canonical.sort();
        canonical.dedup();
        let hardware_model = hardware_model.into();
        if canonical.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A physical device connection needs at least one transport.",
            )
            .detail("field", "transports"));
        }
        if !canonical.contains(&active_transport) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The active transport must be one of the device's transports.",
            )
            .detail("field", "activeTransport")
            .detail("activeTransport", active_transport.as_str()));
        }
        if hardware_model.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A physical device connection needs a hardware model.",
            )
            .detail("field", "hardwareModel"));
        }
        Ok(Self { transports: canonical, active_transport, hardware_model, wireless_set_up, network_address })
    }
}

string_enum! {
    /// Stable reasons a physical device, or one of its capabilities, cannot be used. The raw value
    /// is the `SafeDiagnostic.code` on the wire.
    pub enum PhysicalDeviceDiagnostic {
        /// The host is not trusted: no pairing record, or adb authorization was refused.
        DeviceUntrusted = "device_untrusted",
        /// A device with a live Session is no longer reachable on any transport.
        DeviceDisconnected = "device_disconnected",
        /// A device on Wi-Fi is gone because the system denies Trail the Local Network. Reads as
        /// disconnected, and the Wi-Fi route cannot come back by itself until the user allows it.
        /// iOS only.
        LocalNetworkDenied = "local_network_denied",
        DeveloperModeDisabled = "developer_mode_disabled",
        DeveloperDiskImageMissing = "ddi_missing",
        /// The device's OS is below what this capability needs.
        OsVersionUnsupported = "os_version_unsupported",
        /// A vendor setting blocks the operation (for example Xiaomi "USB debugging (Security
        /// settings)").
        BlockedByVendor = "blocked_by_oem",
        /// The user must unlock the device; Trail never unlocks it on their behalf.
        RequiresUnlock = "requires_unlock",
        /// Real hardware offers no channel for this capability.
        PhysicalUnsupported = "physical_unsupported",
        /// Another mirror owns the device's media session, so this one cannot start. iOS only.
        MediaSessionBusy = "media_session_busy",
        /// Another client started its own stream and the device moved the video there: the mirror
        /// paused and opens again only when asked (taking the screen back). iOS only.
        MediaSessionTaken = "media_session_taken",
        /// The device's accessibility service stopped answering. iOS only.
        AccessibilityServiceUnresponsive = "accessibility_service_unresponsive",
        /// The screen is off, so the mirror is black.
        ScreenOff = "screen_off",
        /// The operation needs an app signed for development (`get-task-allow`); this one is not.
        /// iOS only.
        RequiresDevSignedApp = "requires_dev_signed_app",
        /// The app's signature or provisioning profile does not cover this device's UDID. iOS only.
        SignatureInvalidForUdid = "signature_invalid_for_udid",
        /// The provisioning profile that signs the app is close to expiring. iOS only.
        ProfileExpiring = "profile_expiring",
        /// The provisioning profile that signs the app has expired. iOS only.
        ProfileExpired = "profile_expired",
        /// The build targets the iOS Simulator and cannot run on a physical device.
        SimulatorBuild = "simulator_build",
        /// The build is signed for App Store distribution: only the App Store or TestFlight
        /// installs it. iOS only.
        StoreBuild = "store_build",
        /// The operation needs an artifact Trail installed and remembered; this app was not
        /// installed by it.
        RequiresLocalArtifact = "requires_local_artifact",
    }
}

impl PhysicalDeviceDiagnostic {
    pub fn diagnostic(self) -> SafeDiagnostic {
        self.diagnostic_with_fields(Vec::new())
    }

    pub fn diagnostic_with_fields(self, fields: Vec<DiagnosticField>) -> SafeDiagnostic {
        SafeDiagnostic::new(self.as_str(), self.message(), fields)
    }

    /// Same code with a message that tells the person what to do, for platforms whose fix differs
    /// from the generic text (Android's USB debugging prompt, for example).
    pub fn diagnostic_with_message(self, message: impl Into<String>, fields: Vec<DiagnosticField>) -> SafeDiagnostic {
        SafeDiagnostic::new(self.as_str(), message, fields)
    }

    fn message(self) -> &'static str {
        match self {
            Self::DeviceUntrusted => "The device does not trust this computer yet.",
            Self::DeviceDisconnected => {
                "The device is no longer connected. Plug it back in, or reconnect it over Wi-Fi if it was set up for \
                 that (`trail devices wifi <device>`, once, with the cable in)."
            }
            Self::LocalNetworkDenied => {
                "Local Network access is denied for Trail, so it cannot reach the device on Wi-Fi."
            }
            Self::DeveloperModeDisabled => "Developer Mode is turned off on the device.",
            Self::DeveloperDiskImageMissing => "The device has no developer disk image mounted.",
            Self::OsVersionUnsupported => "The device's OS version is not supported.",
            Self::BlockedByVendor => "A manufacturer setting on the device blocks this operation.",
            Self::RequiresUnlock => "The device must be unlocked.",
            Self::PhysicalUnsupported => "This capability is not available on a physical device.",
            Self::MediaSessionBusy => "Another mirror is using the device's media session.",
            Self::MediaSessionTaken => "Another app took over the device's screen.",
            Self::AccessibilityServiceUnresponsive => "The device's accessibility service stopped answering.",
            Self::ScreenOff => "The device's screen is off.",
            Self::RequiresDevSignedApp => "The app must be signed for development to allow this.",
            Self::SignatureInvalidForUdid => "The app's signature does not cover this device.",
            Self::ProfileExpiring => "The app's provisioning profile is about to expire.",
            Self::ProfileExpired => "The app's provisioning profile has expired.",
            Self::SimulatorBuild => "This build is for the iOS Simulator and cannot run on a physical device.",
            Self::StoreBuild => {
                "This build is signed for the App Store; only the App Store or TestFlight installs it. Use a \
                 development or ad hoc build."
            }
            Self::RequiresLocalArtifact => "Trail has no installed artifact of this app to work from.",
        }
    }
}

string_enum! {
    /// Whether the host reaches a physical device right now. Virtual devices have no presence: the
    /// platform lists them or they are gone.
    pub enum DevicePresence {
        Connected = "connected",
        Disconnected = "disconnected",
    }
}

string_enum! {
    pub enum DeviceObservedState {
        Stopped = "stopped",
        Started = "started",
        Transitioning = "transitioning",
        Unavailable = "unavailable",
        Unknown = "unknown",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DiagnosticField {
    pub key: String,
    pub value: String,
}

impl DiagnosticField {
    pub fn new(key: impl Into<String>, value: impl Into<String>) -> Self {
        Self { key: key.into(), value: value.into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SafeDiagnostic {
    pub code: String,
    pub message: String,
    pub fields: Vec<DiagnosticField>,
}

impl SafeDiagnostic {
    pub fn new(code: impl Into<String>, message: impl Into<String>, fields: Vec<DiagnosticField>) -> Self {
        Self { code: code.into(), message: message.into(), fields }
    }
}

/// What a [`DeviceDescriptor`] is made from. `platform` and `environment` are stated by the
/// provider and checked against the id's namespace.
#[derive(Debug, Clone)]
pub struct DeviceDescriptorInit {
    pub device_id: DeviceId,
    pub platform: DevicePlatform,
    pub environment: DeviceEnvironment,
    pub name: String,
    pub runtime: String,
    pub hardware_model: Option<String>,
    pub model_name: Option<String>,
    pub manufacturer: Option<String>,
    pub observed_state: DeviceObservedState,
    pub boot_identity: Option<String>,
    pub session_readiness: SessionReadiness,
    pub diagnostic: Option<SafeDiagnostic>,
    pub physical_connection: Option<PhysicalDeviceConnection>,
    pub presence: Option<DevicePresence>,
    pub is_known: bool,
    pub is_plugged_in_here: bool,
    pub last_seen_milliseconds: Option<i64>,
    pub last_transport: Option<DeviceTransport>,
    pub last_had_wireless_route: bool,
    pub observed_monotonic_nanoseconds: u64,
}

impl DeviceDescriptorInit {
    /// The required fields, with the platform and environment of the id's namespace and everything
    /// else unreported.
    pub fn new(
        device_id: DeviceId,
        name: impl Into<String>,
        runtime: impl Into<String>,
        observed_state: DeviceObservedState,
        observed_monotonic_nanoseconds: u64,
    ) -> Self {
        let namespace = device_id.namespace();
        Self {
            device_id,
            platform: namespace.platform(),
            environment: namespace.environment(),
            name: name.into(),
            runtime: runtime.into(),
            hardware_model: None,
            model_name: None,
            manufacturer: None,
            observed_state,
            boot_identity: None,
            session_readiness: SessionReadiness::NotProbed,
            diagnostic: None,
            physical_connection: None,
            presence: None,
            is_known: false,
            is_plugged_in_here: false,
            last_seen_milliseconds: None,
            last_transport: None,
            last_had_wireless_route: false,
            observed_monotonic_nanoseconds,
        }
    }
}

pub use trail_runtime::SessionReadiness;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct DeviceDescriptor {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    pub platform: DevicePlatform,
    pub environment: DeviceEnvironment,
    pub name: String,
    pub runtime: String,
    /// The platform's own identifier of the device's hardware model: the iOS Simulator device type
    /// (`com.apple.CoreSimulator.SimDeviceType.iPhone-Duo`), the Android AVD's `hw.device.name`
    /// (`pixel_9_pro_fold`). `None` when the platform does not say.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hardware_model: Option<String>,
    /// The commercial name of the device's model ("iPhone 15 Pro", "Pixel 8", "moto g54 5G"),
    /// resolved once at discovery from the platform's own catalog: the Simulator device type's
    /// name, the iPhone's `ProductType` through the host's device-model types, the SDK hardware
    /// profile of an AVD, the Android device's `ro.product.marketname`/`ro.product.model`. `None`
    /// when no catalog names it; a client then shows `hardware_model`, never `name`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_name: Option<String>,
    /// The maker the platform reports (`ro.product.manufacturer` as the device says it: "Xiaomi"
    /// for Redmi and POCO too, "samsung"; "Apple" for an iPhone). `None` when the platform does not
    /// say.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub manufacturer: Option<String>,
    pub observed_state: DeviceObservedState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub boot_identity: Option<String>,
    pub session_readiness: SessionReadiness,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
    /// Present when the device is a connected physical device: a disconnected one has no
    /// connection to report.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub physical_connection: Option<PhysicalDeviceConnection>,
    /// `None` for a virtual device. A physical device straight from discovery is `Connected`;
    /// `KnownDeviceMerge` marks a remembered one that is gone as `Disconnected`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub presence: Option<DevicePresence>,
    /// True once Trail remembers the device (always for a virtual one, which the platform keeps).
    /// A physical device from discovery is not known until `KnownDeviceMerge` records it.
    pub is_known: bool,
    /// A physical device plugged into this computer but driven by an Appium server on it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub is_plugged_in_here: bool,
    /// Last instant a daemon saw the physical device present. Only for a remembered physical device.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_seen_milliseconds: Option<i64>,
    /// The transport the physical device was last reached through. Only for a remembered physical
    /// device.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_transport: Option<DeviceTransport>,
    /// Whether a Wi-Fi route was listed when the remembered device was last seen (even behind an
    /// active cable): only then can the device come back by itself. Only for a remembered device.
    pub last_had_wireless_route: bool,
    pub observed_monotonic_nanoseconds: u64,
}

impl DeviceDescriptor {
    pub fn new(init: DeviceDescriptorInit) -> TrailResult<Self> {
        if init.name.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Device name must not be empty.")
                .detail("field", "name"));
        }
        if init.runtime.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Device runtime must not be empty.")
                .detail("field", "runtime"));
        }
        let namespace = init.device_id.namespace();
        if init.platform != namespace.platform() || init.environment != namespace.environment() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Device namespace does not match its platform and environment.",
            )
            .detail("deviceId", init.device_id.as_str())
            .detail("platform", init.platform.as_str())
            .detail("environment", init.environment.as_str()));
        }
        let presence = Self::validate_physical(&init)?;
        let physical = namespace.is_local_hardware();
        let reported = |value: Option<String>| value.filter(|text| !text.is_empty());
        Ok(Self {
            device_id: init.device_id,
            platform: init.platform,
            environment: init.environment,
            name: init.name,
            runtime: init.runtime,
            hardware_model: reported(init.hardware_model),
            model_name: reported(init.model_name),
            manufacturer: reported(init.manufacturer),
            observed_state: init.observed_state,
            boot_identity: init.boot_identity,
            session_readiness: init.session_readiness,
            diagnostic: init.diagnostic,
            physical_connection: init.physical_connection,
            presence,
            is_plugged_in_here: init.is_plugged_in_here,
            is_known: if physical { init.is_known } else { init.environment != DeviceEnvironment::Instance },
            last_seen_milliseconds: init.last_seen_milliseconds.filter(|_| physical),
            last_transport: init.last_transport.filter(|_| physical),
            last_had_wireless_route: physical
                && (init.last_had_wireless_route || init.last_transport == Some(DeviceTransport::Network)),
            observed_monotonic_nanoseconds: init.observed_monotonic_nanoseconds,
        })
    }

    /// Returns the presence the descriptor carries: `None` for a virtual device, `Connected` for a
    /// physical one that did not say.
    fn validate_physical(init: &DeviceDescriptorInit) -> TrailResult<Option<DevicePresence>> {
        let id = init.device_id.as_str();
        if !init.device_id.namespace().is_local_hardware() {
            if init.physical_connection.is_some() || init.presence.is_some() {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Only a physical device attached to this computer has a physical connection and a presence.",
                )
                .detail("deviceId", id));
            }
            return Ok(None);
        }
        let presence = init.presence.unwrap_or(DevicePresence::Connected);
        if presence == DevicePresence::Disconnected {
            // A remembered device that is gone: no connection to report, never ready.
            let gone = init.diagnostic.as_ref().is_some_and(|diagnostic| {
                diagnostic.code == PhysicalDeviceDiagnostic::DeviceDisconnected.as_str()
                    || diagnostic.code == PhysicalDeviceDiagnostic::LocalNetworkDenied.as_str()
            });
            if init.observed_state != DeviceObservedState::Unavailable || !gone {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "A disconnected physical device must be unavailable with the \
                     device_disconnected (or local_network_denied) diagnostic.",
                )
                .detail("deviceId", id)
                .detail("observedState", init.observed_state.as_str()));
            }
            return Ok(Some(presence));
        }
        if init.physical_connection.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A physical device must report its connection.",
            )
            .detail("deviceId", id));
        }
        // Trail cannot start real hardware, so "stopped" (a state Trail can leave) never applies.
        if init.observed_state == DeviceObservedState::Stopped {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A physical device is never observed stopped.",
            )
            .detail("deviceId", id));
        }
        if init.observed_state != DeviceObservedState::Started && init.diagnostic.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A physical device that is not ready must carry a diagnostic.",
            )
            .detail("deviceId", id)
            .detail("observedState", init.observed_state.as_str()));
        }
        Ok(Some(presence))
    }

    /// Hardware plugged into this computer, whoever drives it: its data is the person's own.
    pub fn is_persons_own(&self) -> bool {
        self.is_plugged_in_here || self.device_id.namespace().is_local_hardware()
    }

    /// The parts this descriptor was made from, to build a changed copy.
    pub fn to_init(&self) -> DeviceDescriptorInit {
        let this = self.clone();
        DeviceDescriptorInit {
            device_id: this.device_id,
            platform: this.platform,
            environment: this.environment,
            name: this.name,
            runtime: this.runtime,
            hardware_model: this.hardware_model,
            model_name: this.model_name,
            manufacturer: this.manufacturer,
            observed_state: this.observed_state,
            boot_identity: this.boot_identity,
            session_readiness: this.session_readiness,
            diagnostic: this.diagnostic,
            physical_connection: this.physical_connection,
            presence: this.presence,
            is_known: this.is_known,
            is_plugged_in_here: this.is_plugged_in_here,
            last_seen_milliseconds: this.last_seen_milliseconds,
            last_transport: this.last_transport,
            last_had_wireless_route: this.last_had_wireless_route,
            observed_monotonic_nanoseconds: this.observed_monotonic_nanoseconds,
        }
    }

    /// The same descriptor naming its model `model_name` (discovery resolves the name after it
    /// parsed the device).
    pub fn with_model_name(&self, model_name: Option<String>) -> TrailResult<Self> {
        Self::new(DeviceDescriptorInit { model_name, ..self.to_init() })
    }

    /// Whether both say the same about the device, whenever each was observed.
    pub fn has_same_observation(&self, other: &Self) -> bool {
        let mut other = other.clone();
        other.observed_monotonic_nanoseconds = self.observed_monotonic_nanoseconds;
        *self == other
    }

    /// The order devices are listed in: platform, environment, name, canonical id.
    pub fn deterministic_cmp(&self, other: &Self) -> Ordering {
        platform_order(self.platform)
            .cmp(&platform_order(other.platform))
            .then_with(|| environment_order(self.environment).cmp(&environment_order(other.environment)))
            .then_with(|| crate::canonical_name(&self.name).cmp(crate::canonical_name(&other.name)))
            .then_with(|| self.device_id.cmp(&other.device_id))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceDiscoverySnapshot {
    pub devices: Vec<DeviceDescriptor>,
    pub diagnostics: Vec<SafeDiagnostic>,
    /// Platforms skipped because their toolchain is absent. Informational, never a diagnostic.
    pub not_configured: Vec<HostPlatformSetup>,
    /// True only when every discovery provider lacks its toolchain.
    pub configuration_required: bool,
}

impl DeviceDiscoverySnapshot {
    /// Leaves out the devices an Appium server provides, for the clients that only show and drive
    /// the devices of this computer.
    pub fn without_appium_devices(mut self) -> Self {
        self.devices.retain(|device| !device.device_id.namespace().is_appium());
        self
    }
}

impl DeviceDiscoverySnapshot {
    pub fn new(devices: Vec<DeviceDescriptor>, diagnostics: Vec<SafeDiagnostic>) -> Self {
        Self { devices, diagnostics, not_configured: Vec::new(), configuration_required: false }
    }
}
