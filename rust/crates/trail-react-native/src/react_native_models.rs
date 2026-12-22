use serde::{Deserialize, Deserializer, Serialize};
use std::collections::{BTreeSet, HashMap};
use std::fmt;
use trail_base::{DeviceEnvironment, DevicePlatform};
use trail_device::DeviceDescriptor;

/// A Metro dev server Trail can reach from the host, e.g. `127.0.0.1:8081`.
///
/// The origin matters: Metro's inspector proxy (and Expo's stricter wrapper) only accepts a
/// debugger WebSocket whose `Origin` matches the server's own base URL, so every request reuses
/// the exact origin this endpoint was reached with.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MetroEndpoint {
    pub host: String,
    pub port: u16,
}

impl MetroEndpoint {
    /// An endpoint of this machine.
    pub fn new(port: u16) -> Self {
        Self { host: "127.0.0.1".into(), port }
    }

    /// `http://127.0.0.1:8081`, the `Origin` of the debugger WebSocket (Expo requires this exact
    /// one), and the base of every HTTP request.
    pub fn origin(&self) -> String {
        format!("http://{}:{}", self.host, self.port)
    }

    pub fn url(&self, path: &str) -> String {
        format!("{}/{path}", self.origin())
    }
}

impl fmt::Display for MetroEndpoint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}:{}", self.host, self.port)
    }
}

/// What a React Native target reports it can do (Metro `/json/list` → `reactNative.capabilities`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ReactNativeTargetCapabilities {
    /// Several debuggers may attach at once; without it a new debugger evicts the previous one.
    #[serde(rename = "supportsMultipleDebuggers")]
    pub supports_multiple_debuggers: bool,
    /// The debugger socket survives a JS reload.
    #[serde(rename = "nativePageReloads")]
    pub native_page_reloads: bool,
}

/// One debuggable page as Metro lists it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct MetroTarget {
    pub id: String,
    pub title: String,
    pub description: String,
    pub app_id: Option<String>,
    pub device_name: Option<String>,
    pub logical_device_id: Option<String>,
    pub web_socket_debugger_url: String,
    pub capabilities: ReactNativeTargetCapabilities,
}

impl<'de> Deserialize<'de> for MetroTarget {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Block {
            #[serde(rename = "logicalDeviceId")]
            logical_device_id: Option<String>,
            capabilities: Option<HashMap<String, bool>>,
        }
        #[derive(Deserialize)]
        struct Raw {
            id: String,
            title: Option<String>,
            description: Option<String>,
            #[serde(rename = "appId")]
            app_id: Option<String>,
            #[serde(rename = "deviceName")]
            device_name: Option<String>,
            #[serde(rename = "webSocketDebuggerUrl")]
            web_socket_debugger_url: String,
            #[serde(rename = "reactNative")]
            react_native: Option<Block>,
        }
        let raw = Raw::deserialize(deserializer)?;
        let block = raw.react_native;
        let has = |name: &str| {
            block.as_ref().and_then(|block| block.capabilities.as_ref()?.get(name).copied()).unwrap_or(false)
        };
        let capabilities = ReactNativeTargetCapabilities {
            supports_multiple_debuggers: has("supportsMultipleDebuggers"),
            native_page_reloads: has("nativePageReloads"),
        };
        Ok(Self {
            id: raw.id,
            title: raw.title.unwrap_or_default(),
            description: raw.description.unwrap_or_default(),
            app_id: raw.app_id,
            device_name: raw.device_name,
            logical_device_id: block.and_then(|block| block.logical_device_id),
            web_socket_debugger_url: raw.web_socket_debugger_url,
            capabilities,
        })
    }
}

impl MetroTarget {
    /// One running app instance on one device: React Native's `logicalDeviceId` (on iOS a hash of
    /// the app's vendor id and bundle, stable across reloads and relaunches), else the page id.
    pub fn instance_key(&self) -> &str {
        self.logical_device_id.as_deref().unwrap_or(&self.id)
    }

    /// Page number after the device prefix (`<logicalDeviceId>-<page>`), newest is highest.
    pub(crate) fn page_number(&self) -> i64 {
        self.id.split('-').rfind(|part| !part.is_empty()).and_then(|page| page.parse().ok()).unwrap_or(0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ReactNativePlatform {
    Ios,
    Android,
}

/// How Trail recognises its device among Metro's targets.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct ReactNativeDeviceIdentity {
    pub platform: ReactNativePlatform,
    /// iOS: the device name, which RN reports verbatim (`UIDevice.name`). Android: the product model
    /// (`ro.product.model`), which RN reports inside a longer device name.
    pub name: String,
    /// Other names RN may report for this device: since iOS 16 an app on a physical iPhone sees the
    /// generic model name ("iPhone", "iPad") unless it has the user-assigned-name entitlement.
    pub alternative_names: Vec<String>,
    /// Names of the other devices Trail knows (a Simulator named "iPhone"): a target reporting one
    /// of them is never this device's through an alternative name.
    pub excluded_names: BTreeSet<String>,
    /// Generic names another physical device's app may report ("iPhone"): a device whose own name is
    /// one of them cannot tell its target from that device's by name alone.
    pub contested_names: BTreeSet<String>,
    /// The target must prove it runs on this device (a marker written through it shows up in this
    /// device's own log) before Trail attaches. A physical device's name does not identify it: two
    /// iPhones both report "iPhone", two phones of one model the same model. A Simulator's or an
    /// emulator's name is unique on the host, so the name alone does.
    pub requires_ownership_proof: bool,
    /// Trail knows another physical device of this platform. Without one, a physical device's single
    /// matching target is its own, with or without a log challenge: nothing else could claim it.
    pub has_physical_peers: bool,
}

impl ReactNativeDeviceIdentity {
    /// A device known by its name alone; the fields say the rest.
    pub fn new(platform: ReactNativePlatform, name: impl Into<String>) -> Self {
        Self {
            platform,
            name: name.into(),
            alternative_names: Vec::new(),
            excluded_names: BTreeSet::new(),
            contested_names: BTreeSet::new(),
            requires_ownership_proof: false,
            has_physical_peers: true,
        }
    }

    /// The same identity, aware of the other devices Trail knows (of the same platform): their names
    /// are excluded from this device's alternative names, the generic names their apps may report are
    /// contested, and whether any is physical decides if a lone target still needs proof.
    pub fn excluding(&self, other_devices: &[DeviceDescriptor]) -> Self {
        let mut identity = self.clone();
        identity
            .excluded_names
            .extend(other_devices.iter().map(|device| device.name.clone()).filter(|name| *name != self.name));
        for device in other_devices {
            if device.platform == DevicePlatform::Ios && device.environment == DeviceEnvironment::Physical {
                let generic = Self::apple_generic_names(device.hardware_model.as_deref());
                identity.contested_names.extend(generic.iter().map(|name| (*name).to_owned()));
            }
        }
        identity.has_physical_peers =
            other_devices.iter().any(|device| device.environment == DeviceEnvironment::Physical);
        identity
    }

    /// The name an app on a physical Apple device sees without the user-assigned-name entitlement
    /// (`UIDevice.model`), by hardware family.
    pub fn apple_generic_names(hardware_model: Option<&str>) -> &'static [&'static str] {
        let Some(model) = hardware_model else { return &["iPhone", "iPad"] };
        if model.starts_with("iPhone") {
            &["iPhone"]
        } else if model.starts_with("iPad") {
            &["iPad"]
        } else if model.starts_with("iPod") {
            &["iPod touch"]
        } else {
            &[]
        }
    }
}

/// Whether the selected app can be inspected over Metro right now, and why not when it can't.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ReactNativeInspectionState {
    /// A Metro answers and lists exactly one target for this app on this device.
    Connected,
    /// No Metro answered on any candidate endpoint.
    NoMetro,
    /// Metro answers but has no target for this app on this device (release build, other app,
    /// app not running).
    TargetNotFound,
    /// Metro lists this app on a device Trail cannot tell apart by name, and the target could not
    /// prove it runs on this one (it allows one debugger, or its marker never reached this device's
    /// log); Trail will not guess.
    AmbiguousTarget,
    /// Another debugger (React Native DevTools) took the app, which allows one at a time. Trail
    /// does not take it back on its own; reconnecting does.
    Displaced,
}

impl ReactNativeInspectionState {
    pub const ALL: [Self; 5] =
        [Self::Connected, Self::NoMetro, Self::TargetNotFound, Self::AmbiguousTarget, Self::Displaced];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Connected => "connected",
            Self::NoMetro => "noMetro",
            Self::TargetNotFound => "targetNotFound",
            Self::AmbiguousTarget => "ambiguousTarget",
            Self::Displaced => "displaced",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// Result of looking for the selected app's React Native inspector.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ReactNativeStatus {
    pub state: ReactNativeInspectionState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub metro: Option<MetroEndpoint>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<ReactNativeStatusTarget>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ReactNativeStatusTarget {
    pub id: String,
    #[serde(rename = "deviceName", default, skip_serializing_if = "Option::is_none")]
    pub device_name: Option<String>,
    pub capabilities: ReactNativeTargetCapabilities,
    /// Read from the app once per target (`ReactNativeApplication.metadataUpdated`).
    #[serde(rename = "reactNativeVersion", default, skip_serializing_if = "Option::is_none")]
    pub react_native_version: Option<String>,
}
