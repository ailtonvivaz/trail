//! Stable, namespaced device identity.

use std::cmp::Ordering;
use std::fmt;
use std::hash::{Hash, Hasher};
use std::str::FromStr;

use crate::error::{TrailError, TrailErrorCode};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DevicePlatform {
    Ios,
    Android,
}

impl DevicePlatform {
    pub const ALL: [Self; 2] = [Self::Ios, Self::Android];

    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Ios => "ios",
            Self::Android => "android",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DeviceEnvironment {
    Simulator,
    Emulator,
    Physical,
    Instance,
}

impl DeviceEnvironment {
    pub const ALL: [Self; 4] = [Self::Simulator, Self::Emulator, Self::Physical, Self::Instance];

    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Simulator => "simulator",
            Self::Emulator => "emulator",
            Self::Physical => "physical",
            Self::Instance => "instance",
        }
    }
}

/// One device variant. Each namespace names exactly one platform and environment, and the runtime
/// routes every device to the single adapter registered for its namespace.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum DeviceNamespace {
    #[serde(rename = "ios-simulator")]
    IosSimulator,
    #[serde(rename = "android-emulator")]
    AndroidEmulator,
    /// A real iPhone or iPad. The native identifier is the hardware UDID.
    #[serde(rename = "ios-device")]
    IosDevice,
    /// A real Android device. The native identifier is `ro.serialno`, never a transport address.
    #[serde(rename = "android-device")]
    AndroidDevice,
    #[serde(rename = "ios-instance")]
    IosInstance,
    #[serde(rename = "android-instance")]
    AndroidInstance,
    /// A real iPhone or iPad behind an Appium server. The native identifier of the four Appium
    /// namespaces is made when the device is saved.
    #[serde(rename = "ios-appium-device")]
    IosAppiumDevice,
    #[serde(rename = "ios-appium-simulator")]
    IosAppiumSimulator,
    #[serde(rename = "android-appium-device")]
    AndroidAppiumDevice,
    #[serde(rename = "android-appium-emulator")]
    AndroidAppiumEmulator,
}

impl DeviceNamespace {
    /// The namespaces of devices an Appium server provides.
    pub const APPIUM: [Self; 4] =
        [Self::IosAppiumDevice, Self::IosAppiumSimulator, Self::AndroidAppiumDevice, Self::AndroidAppiumEmulator];

    pub const ALL: [Self; 10] = [
        Self::IosSimulator,
        Self::AndroidEmulator,
        Self::IosDevice,
        Self::AndroidDevice,
        Self::IosInstance,
        Self::AndroidInstance,
        Self::IosAppiumDevice,
        Self::IosAppiumSimulator,
        Self::AndroidAppiumDevice,
        Self::AndroidAppiumEmulator,
    ];

    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::IosSimulator => "ios-simulator",
            Self::AndroidEmulator => "android-emulator",
            Self::IosDevice => "ios-device",
            Self::AndroidDevice => "android-device",
            Self::IosInstance => "ios-instance",
            Self::AndroidInstance => "android-instance",
            Self::IosAppiumDevice => "ios-appium-device",
            Self::IosAppiumSimulator => "ios-appium-simulator",
            Self::AndroidAppiumDevice => "android-appium-device",
            Self::AndroidAppiumEmulator => "android-appium-emulator",
        }
    }

    #[must_use]
    pub fn platform(self) -> DevicePlatform {
        match self {
            Self::IosSimulator
            | Self::IosDevice
            | Self::IosInstance
            | Self::IosAppiumDevice
            | Self::IosAppiumSimulator => DevicePlatform::Ios,
            Self::AndroidEmulator
            | Self::AndroidDevice
            | Self::AndroidInstance
            | Self::AndroidAppiumDevice
            | Self::AndroidAppiumEmulator => DevicePlatform::Android,
        }
    }

    #[must_use]
    pub fn environment(self) -> DeviceEnvironment {
        match self {
            Self::IosSimulator | Self::IosAppiumSimulator => DeviceEnvironment::Simulator,
            Self::AndroidEmulator | Self::AndroidAppiumEmulator => DeviceEnvironment::Emulator,
            Self::IosDevice | Self::AndroidDevice | Self::IosAppiumDevice | Self::AndroidAppiumDevice => {
                DeviceEnvironment::Physical
            }
            Self::IosInstance | Self::AndroidInstance => DeviceEnvironment::Instance,
        }
    }

    /// Real hardware attached to this computer: the only devices that have a connection of their
    /// own to report, and that Trail can neither turn on nor off.
    #[must_use]
    pub fn is_local_hardware(self) -> bool {
        matches!(self, Self::IosDevice | Self::AndroidDevice)
    }

    #[must_use]
    pub fn is_appium(self) -> bool {
        Self::APPIUM.contains(&self)
    }
}

/// Stable, namespaced identity for a device, written `<namespace>:<native identifier>`.
///
/// The native identifier is percent encoded outside the RFC 3986 unreserved set. Parsing accepts
/// only the canonical spelling, so equality and persistence are plain string operations and do not
/// depend on any URL library.
#[derive(Clone)]
pub struct DeviceId {
    namespace: DeviceNamespace,
    native_identifier: String,
    raw: String,
}

impl DeviceId {
    pub fn new(namespace: DeviceNamespace, native_identifier: impl Into<String>) -> Result<Self, TrailError> {
        let native_identifier = native_identifier.into();
        if native_identifier.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Device native identifier must not be empty.",
            )
            .detail("field", "nativeIdentifier"));
        }
        if namespace.environment() == DeviceEnvironment::Instance
            && (native_identifier.len() != 32
                || !native_identifier.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)))
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Use the device ID from the list of app instances.",
            )
            .detail("field", "deviceId"));
        }
        let raw = format!("{}:{}", namespace.as_str(), percent_encode(&native_identifier));
        Ok(Self { namespace, native_identifier, raw })
    }

    /// Temporary app targets are local to one daemon and have no device catalog entry.
    pub fn is_instance(&self) -> bool {
        self.namespace.environment() == DeviceEnvironment::Instance
    }

    /// A device name may also be a human-readable catalog selector. An instance namespace
    /// always names a temporary target, so a client can reject it before asking for consent.
    pub fn check_system_selector(selector: &str) -> Result<(), TrailError> {
        if let Some((prefix, _)) = selector.split_once(':')
            && DeviceNamespace::ALL
                .into_iter()
                .any(|n| n.environment() == DeviceEnvironment::Instance && n.as_str() == prefix)
        {
            Self::parse(selector)?.require_system()?;
        }
        Ok(())
    }

    pub fn require_system(&self) -> Result<(), TrailError> {
        if self.is_instance() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "An app instance has no device system to manage. To delete its temporary data, discard the instance.",
            )
            .detail("reason", "instance_lifecycle"));
        }
        Ok(())
    }

    pub fn require_instance(&self) -> Result<(), TrailError> {
        if !self.is_instance() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Name a local app instance to discard."));
        }
        Ok(())
    }

    /// Temporary app data never leaves the host through a paired device connection.
    pub fn check_access(&self, through_remote: bool) -> Result<(), TrailError> {
        if through_remote && self.is_instance() {
            return Err(TrailError::new(TrailErrorCode::Forbidden, "App instances are local to this host.")
                .detail("reason", "local_instance_required"));
        }
        if through_remote && self.namespace.is_appium() {
            return Err(TrailError::new(
                TrailErrorCode::Forbidden,
                "A device an Appium server provides is used only from the computer that saved it.",
            )
            .detail("reason", "local_device_required"));
        }
        Ok(())
    }

    /// Parses the canonical spelling, and only it.
    pub fn parse(raw: &str) -> Result<Self, TrailError> {
        let Some((namespace, encoded)) = raw.split_once(':') else {
            return Err(invalid(raw, "missing namespace separator"));
        };
        let Some(namespace) = DeviceNamespace::ALL.into_iter().find(|candidate| candidate.as_str() == namespace) else {
            return Err(invalid(raw, "unknown namespace"));
        };
        if encoded.is_empty() {
            return Err(invalid(raw, "empty native identifier"));
        }
        let native_identifier = percent_decode(encoded, raw)?;
        // An escaped unreserved byte decodes fine but is a second spelling of the same device.
        if native_identifier.is_empty() || percent_encode(&native_identifier) != encoded {
            return Err(invalid(raw, "non-canonical percent encoding"));
        }
        Self::new(namespace, native_identifier)
    }

    #[must_use]
    pub fn namespace(&self) -> DeviceNamespace {
        self.namespace
    }

    #[must_use]
    pub fn native_identifier(&self) -> &str {
        &self.native_identifier
    }

    /// The canonical spelling.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.raw
    }
}

impl FromStr for DeviceId {
    type Err = TrailError;

    fn from_str(raw: &str) -> Result<Self, Self::Err> {
        Self::parse(raw)
    }
}

impl fmt::Display for DeviceId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.raw)
    }
}

impl fmt::Debug for DeviceId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "DeviceId({})", self.raw)
    }
}

// The canonical spelling determines the other fields, so identity and order are those of `raw`.
impl PartialEq for DeviceId {
    fn eq(&self, other: &Self) -> bool {
        self.raw == other.raw
    }
}

impl Eq for DeviceId {}

impl Hash for DeviceId {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.raw.hash(state);
    }
}

impl PartialOrd for DeviceId {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for DeviceId {
    fn cmp(&self, other: &Self) -> Ordering {
        self.raw.cmp(&other.raw)
    }
}

impl Serialize for DeviceId {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.raw)
    }
}

impl<'de> Deserialize<'de> for DeviceId {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(deserializer)?;
        Self::parse(&raw).map_err(|error| serde::de::Error::custom(error.message))
    }
}

fn invalid(value: &str, reason: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "Device ID is invalid.")
        .detail("field", "deviceId")
        .detail("value", value)
        .detail("reason", reason)
}

fn is_unreserved(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~')
}

fn percent_encode(value: &str) -> String {
    const HEXADECIMAL: &[u8; 16] = b"0123456789ABCDEF";
    let mut output = String::with_capacity(value.len());
    for byte in value.bytes() {
        if is_unreserved(byte) {
            output.push(char::from(byte));
        } else {
            output.push('%');
            output.push(char::from(HEXADECIMAL[usize::from(byte >> 4)]));
            output.push(char::from(HEXADECIMAL[usize::from(byte & 0x0F)]));
        }
    }
    output
}

fn percent_decode(value: &str, original: &str) -> Result<String, TrailError> {
    // Lowercase digits are not canonical, so they do not count as an escape.
    fn digit(byte: u8) -> Option<u8> {
        match byte {
            b'0'..=b'9' => Some(byte - b'0'),
            b'A'..=b'F' => Some(byte - b'A' + 10),
            _ => None,
        }
    }

    let mut input = value.bytes();
    let mut output = Vec::with_capacity(value.len());
    while let Some(byte) = input.next() {
        if byte == b'%' {
            let (Some(high), Some(low)) = (input.next().and_then(digit), input.next().and_then(digit)) else {
                return Err(invalid(original, "malformed percent escape"));
            };
            output.push((high << 4) | low);
        } else if is_unreserved(byte) {
            output.push(byte);
        } else {
            return Err(invalid(original, "native identifier is not percent encoded"));
        }
    }
    String::from_utf8(output).map_err(|_| invalid(original, "native identifier is not valid UTF-8"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn details(error: &TrailError) -> Vec<(&str, &str)> {
        error.details.iter().map(|detail| (detail.key.as_str(), detail.value.as_str())).collect()
    }

    #[test]
    fn device_ids_round_trip_in_canonical_form() {
        for (namespace, native, expected) in [
            (
                DeviceNamespace::IosSimulator,
                "11111111-2222-3333-4444-555555555555",
                "ios-simulator:11111111-2222-3333-4444-555555555555",
            ),
            (
                DeviceNamespace::AndroidEmulator,
                "serial:with spaces/and-ç",
                "android-emulator:serial%3Awith%20spaces%2Fand-%C3%A7",
            ),
        ] {
            let created = DeviceId::new(namespace, native).unwrap();
            let parsed = DeviceId::parse(expected).unwrap();

            assert_eq!(created.as_str(), expected);
            assert_eq!(parsed, created);
            assert_eq!(parsed.native_identifier(), native);
            assert_eq!(parsed.to_string(), expected);
        }
    }

    #[test]
    fn malformed_or_non_canonical_ids_are_rejected() {
        for (value, reason) in [
            ("missing-separator", "missing namespace separator"),
            ("unknown:value", "unknown namespace"),
            ("ios-simulator:", "empty native identifier"),
            ("ios-simulator:raw space", "native identifier is not percent encoded"),
            ("ios-simulator:%zz", "malformed percent escape"),
            ("ios-simulator:%2f", "malformed percent escape"),
            ("ios-simulator:%FF", "native identifier is not valid UTF-8"),
            ("ios-simulator:%41", "non-canonical percent encoding"),
        ] {
            let error = DeviceId::parse(value).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument, "{value}");
            assert_eq!(details(&error), [("field", "deviceId"), ("value", value), ("reason", reason)]);
        }
    }

    #[test]
    fn instances_are_distinct_from_system_devices() {
        for (raw, platform) in [
            ("ios-instance:0123456789abcdef0123456789abcdef", DevicePlatform::Ios),
            ("android-instance:0123456789abcdef0123456789abcdef", DevicePlatform::Android),
        ] {
            let id = DeviceId::parse(raw).unwrap();
            assert_eq!(id.check_access(true).unwrap_err().code, TrailErrorCode::Forbidden);
            assert_eq!(id.check_access(false), Ok(()));
            assert_eq!(DeviceId::check_system_selector(raw).unwrap_err().code, TrailErrorCode::CapabilityUnavailable);
            assert!(id.require_instance().is_ok());
            assert_eq!((id.is_instance(), id.namespace().platform(), id.as_str()), (true, platform, raw));
        }
        assert!(DeviceId::check_system_selector("Example Phone").is_ok());
        assert!(DeviceId::check_system_selector("ios-simulator:1").is_ok());
        assert!(DeviceId::parse("ios-simulator:1").unwrap().require_instance().is_err());
        for invalid in ["ios-instance:example", "android-instance:0123456789ABCDEF0123456789ABCDEF", "ios-instance:%2F"]
        {
            assert!(DeviceId::parse(invalid).is_err());
        }
        for namespace in DeviceNamespace::ALL {
            assert_eq!(
                DeviceId::new(namespace, "0".repeat(32)).unwrap().is_instance(),
                namespace.as_str().ends_with("-instance")
            );
        }
    }

    #[test]
    fn serde_uses_the_canonical_string() {
        let id = DeviceId::new(DeviceNamespace::IosDevice, "a b").unwrap();
        let json = serde_json::to_string(&id).unwrap();

        assert_eq!(json, r#""ios-device:a%20b""#);
        assert_eq!(serde_json::from_str::<DeviceId>(&json).unwrap(), id);
        assert!(serde_json::from_str::<DeviceId>(r#""ios-device:a b""#).is_err());
    }
}
