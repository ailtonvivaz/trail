//! The servers and devices the person saved, in a folder only this user can read: the access key
//! is in there.

use std::collections::HashSet;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use reqwest::Url;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use trail_base::{
    DeviceEnvironment, DeviceId, DeviceNamespace, DevicePlatform, TrailError, TrailErrorCode, TrailResult,
};
use trail_host::secure_fs;

use crate::locked;

const DEFAULT_IDLE_LIMIT_SECONDS: u64 = 300;
const IDLE_LIMIT_SECONDS: std::ops::RangeInclusive<u64> = 30..=3600;

/// An access key. It prints as nothing and leaves this crate only towards its server.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Secret(String);

impl Secret {
    pub fn new(value: impl Into<String>) -> Self {
        Self(value.into())
    }

    pub(crate) fn expose(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Secret(…)")
    }
}

#[derive(Debug, Clone)]
pub struct NewAppiumServer {
    pub name: String,
    pub url: String,
    pub username: Option<String>,
    pub access_key: Option<Secret>,
    /// Accepts `http` to an address that is not this computer or its network.
    pub allow_plain_http: bool,
}

/// A saved server, without its key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppiumServer {
    pub name: String,
    pub url: String,
    pub username: Option<String>,
}

#[derive(Debug, Clone)]
pub struct NewAppiumDevice {
    pub name: String,
    pub server: String,
    pub platform: DevicePlatform,
    pub environment: DeviceEnvironment,
    pub model: Option<String>,
    pub os_version: Option<String>,
    pub app: Option<String>,
    /// Extra capabilities, sent as they are.
    pub capabilities: Map<String, Value>,
    pub idle_limit_seconds: Option<u64>,
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppiumDevice {
    pub device_id: DeviceId,
    pub name: String,
    pub server: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub capabilities: Map<String, Value>,
    pub idle_limit_seconds: u64,
}

impl fmt::Debug for AppiumDevice {
    /// The app's address and the extra capabilities are private.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AppiumDevice")
            .field("device_id", &self.device_id)
            .field("server", &self.server)
            .finish_non_exhaustive()
    }
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoredServer {
    pub(crate) name: String,
    pub(crate) url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) username: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) access_key: Option<Secret>,
}

impl StoredServer {
    pub(crate) fn credentials(&self) -> Option<(&str, &Secret)> {
        self.username.as_deref().zip(self.access_key.as_ref())
    }
}

#[derive(Default, Serialize, Deserialize)]
struct Stored {
    #[serde(default)]
    servers: Vec<StoredServer>,
    #[serde(default)]
    devices: Vec<AppiumDevice>,
}

/// The saved servers and devices. One daemon writes it.
pub struct AppiumRegistry {
    directory: PathBuf,
    writing: Mutex<()>,
}

impl AppiumRegistry {
    pub fn new(data_home: &Path) -> Self {
        Self { directory: data_home.join("appium"), writing: Mutex::new(()) }
    }

    pub(crate) fn directory(&self) -> &Path {
        &self.directory
    }

    pub fn servers(&self) -> TrailResult<Vec<AppiumServer>> {
        Ok(self.load()?.servers.into_iter().map(public).collect())
    }

    pub fn devices(&self) -> TrailResult<Vec<AppiumDevice>> {
        Ok(self.load()?.devices)
    }

    pub fn device(&self, device_id: &DeviceId) -> TrailResult<AppiumDevice> {
        self.load()?.devices.into_iter().find(|device| &device.device_id == device_id).ok_or_else(|| {
            TrailError::new(TrailErrorCode::DeviceNotFound, "No saved Appium device has this ID.")
                .detail("deviceId", device_id.as_str())
        })
    }

    pub(crate) fn stored_server(&self, name: &str) -> TrailResult<StoredServer> {
        self.load()?.servers.into_iter().find(|server| server.name == name).ok_or_else(|| unknown_server(name))
    }

    /// Whether the server called `name` runs on this computer. One that cannot be read counts as it.
    pub(crate) fn is_on_this_computer(&self, name: &str) -> bool {
        self.stored_server(name)
            .ok()
            .and_then(|server| Url::parse(&server.url).ok())
            .is_none_or(|url| is_this_computer(&url))
    }

    pub fn add_server(&self, new: NewAppiumServer) -> TrailResult<AppiumServer> {
        let name = checked_name(&new.name)?;
        let url = checked_url(&new.url, new.allow_plain_http)?;
        let username = new.username.filter(|text| !text.is_empty());
        let access_key = new.access_key.filter(|key| !key.expose().is_empty());
        if username.is_some() != access_key.is_some() {
            return Err(invalid(
                "Give the user name and the access key together, or neither for a server without sign-in.",
                if username.is_some() { "accessKey" } else { "username" },
            ));
        }
        self.change(|stored| {
            if stored.servers.iter().any(|server| same_name(&server.name, &name)) {
                return Err(invalid(
                    "A server with this name is already saved. Remove it first or pick another name.",
                    "name",
                ));
            }
            let server = StoredServer { name, url: url.into(), username, access_key };
            stored.servers.push(server.clone());
            Ok(public(server))
        })
    }

    pub fn remove_server(&self, name: &str) -> TrailResult<()> {
        self.change(|stored| {
            let used: Vec<&str> = stored
                .devices
                .iter()
                .filter(|device| device.server == name)
                .map(|device| device.name.as_str())
                .collect();
            if !used.is_empty() {
                return Err(invalid(&format!("Remove the devices of this server first: {}.", used.join(", ")), "name"));
            }
            let before = stored.servers.len();
            stored.servers.retain(|server| server.name != name);
            if stored.servers.len() == before {
                return Err(unknown_server(name));
            }
            Ok(())
        })
    }

    pub fn add_device(&self, new: NewAppiumDevice) -> TrailResult<AppiumDevice> {
        let name = checked_name(&new.name)?;
        let namespace = namespace(new.platform, new.environment)?;
        refuse_repeated_options(&new)?;
        let idle_limit_seconds = new.idle_limit_seconds.unwrap_or(DEFAULT_IDLE_LIMIT_SECONDS);
        if !IDLE_LIMIT_SECONDS.contains(&idle_limit_seconds) {
            return Err(invalid("The idle limit goes from 30 seconds to 1 hour.", "idleLimitSeconds"));
        }
        let device_id = DeviceId::new(namespace, uuid::Uuid::new_v4().simple().to_string())?;
        self.change(|stored| {
            if !stored.servers.iter().any(|server| server.name == new.server) {
                let saved: Vec<&str> = stored.servers.iter().map(|server| server.name.as_str()).collect();
                let hint = if saved.is_empty() {
                    "A person adds one with `trail appium server add`.".to_owned()
                } else {
                    format!("Saved servers: {}.", saved.join(", "))
                };
                return Err(invalid(&format!("No server named \"{}\" is saved. {hint}", new.server), "server"));
            }
            if stored.devices.iter().any(|device| same_name(&device.name, &name)) {
                return Err(invalid(
                    "A device with this name is already saved. Remove it first or pick another name.",
                    "name",
                ));
            }
            let text = |value: Option<String>| value.filter(|text| !text.is_empty());
            let device = AppiumDevice {
                device_id,
                name,
                server: new.server,
                model: text(new.model),
                os_version: text(new.os_version),
                app: text(new.app),
                capabilities: new.capabilities,
                idle_limit_seconds,
            };
            stored.devices.push(device.clone());
            Ok(device)
        })
    }

    pub(crate) fn remove_device(&self, device_id: &DeviceId) -> TrailResult<AppiumDevice> {
        self.change(|stored| {
            let index = stored.devices.iter().position(|device| &device.device_id == device_id).ok_or_else(|| {
                TrailError::new(TrailErrorCode::DeviceNotFound, "No saved Appium device has this ID.")
                    .detail("deviceId", device_id.as_str())
            })?;
            Ok(stored.devices.remove(index))
        })
    }

    fn file(&self) -> PathBuf {
        self.directory.join("registry-v1.json")
    }

    fn load(&self) -> TrailResult<Stored> {
        read_json(&self.file())
    }

    fn change<T>(&self, change: impl FnOnce(&mut Stored) -> TrailResult<T>) -> TrailResult<T> {
        let _writing = locked(&self.writing);
        let mut stored = self.load()?;
        let result = change(&mut stored)?;
        write_json(&self.directory, &self.file(), &stored)?;
        Ok(result)
    }
}

/// A private state file, or the empty value when there is none yet.
pub(crate) fn read_json<T: Default + serde::de::DeserializeOwned>(path: &Path) -> TrailResult<T> {
    if !path.exists() {
        return Ok(T::default());
    }
    let bytes = secure_fs::read_private_file(path).map_err(|_| storage_error())?;
    serde_json::from_slice(&bytes).map_err(|_| storage_error())
}

pub(crate) fn write_json<T: Serialize>(directory: &Path, path: &Path, value: &T) -> TrailResult<()> {
    let bytes = serde_json::to_vec(value).map_err(|_| storage_error())?;
    if bytes.len() as u64 > secure_fs::MAXIMUM_STATE_FILE_BYTES {
        return Err(invalid("Too many saved Appium devices or options. Remove some first.", "capabilities"));
    }
    secure_fs::create_private_directory(directory).map_err(|_| storage_error())?;
    secure_fs::write_private_file(path, &bytes).map_err(|_| storage_error())
}

fn storage_error() -> TrailError {
    TrailError::new(
        TrailErrorCode::Internal,
        "The saved Appium connections could not be read or written. Check the permissions of Trail's data folder.",
    )
}

fn public(server: StoredServer) -> AppiumServer {
    AppiumServer { name: server.name, url: server.url, username: server.username }
}

fn invalid(message: &str, field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", field)
}

fn unknown_server(name: &str) -> TrailError {
    invalid(&format!("No server named \"{name}\" is saved. Add the server first."), "server")
}

fn same_name(a: &str, b: &str) -> bool {
    a.to_lowercase() == b.to_lowercase()
}

fn checked_name(name: &str) -> TrailResult<String> {
    let name = name.trim();
    if name.is_empty() || name.len() > 100 || name.chars().any(char::is_control) {
        return Err(invalid("Give a name of up to 100 characters.", "name"));
    }
    Ok(name.to_owned())
}

fn checked_url(raw: &str, allow_plain_http: bool) -> TrailResult<Url> {
    let url = Url::parse(raw.trim())
        .ok()
        .filter(|url| matches!(url.scheme(), "http" | "https") && url.host_str().is_some())
        .ok_or_else(|| invalid("Give the server's address, such as https://appium.example.com/wd/hub.", "url"))?;
    if !url.username().is_empty() || url.password().is_some() {
        return Err(invalid(
            "Take the user name and key out of the address. Give the user name on its own, and type the access key \
             when asked or set it in the environment.",
            "url",
        ));
    }
    if url.query().is_some() || url.fragment().is_some() {
        return Err(invalid("Give the address without anything after \"?\" or \"#\".", "url"));
    }
    if url.scheme() == "http" && !allow_plain_http && !is_local_address(&url) {
        return Err(invalid(
            "This address sends the access key unprotected. Use https, or accept plain http for this server.",
            "url",
        ));
    }
    Ok(url)
}

pub(crate) fn is_this_computer(url: &Url) -> bool {
    let Some(host) = url.host_str() else { return false };
    let host = host.trim_start_matches('[').trim_end_matches(']').trim_end_matches('.').to_ascii_lowercase();
    if let Ok(address) = host.parse::<std::net::IpAddr>() {
        let address = address.to_canonical();
        // Only an address of this computer can be bound here; nothing is sent.
        return address.is_loopback() || address.is_unspecified() || std::net::UdpSocket::bind((address, 0)).is_ok();
    }
    host == "localhost"
        || host.ends_with(".localhost")
        || trail_host::local_host_name()
            .is_some_and(|name| host == name || Some(host.as_str()) == name.strip_suffix(".local"))
}

/// This computer or an address of its own network, where `http` is accepted.
pub(crate) fn is_local_address(url: &Url) -> bool {
    let Some(host) = url.host_str() else { return false };
    if host == "localhost" || host.ends_with(".local") {
        return true;
    }
    match host.trim_start_matches('[').trim_end_matches(']').parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(address)) => address.is_loopback() || address.is_private() || address.is_link_local(),
        Ok(std::net::IpAddr::V6(address)) => {
            address.is_loopback() || address.is_unique_local() || address.is_unicast_link_local()
        }
        Err(_) => false,
    }
}

fn namespace(platform: DevicePlatform, environment: DeviceEnvironment) -> TrailResult<DeviceNamespace> {
    DeviceNamespace::APPIUM
        .into_iter()
        .find(|namespace| namespace.platform() == platform && namespace.environment() == environment)
        .ok_or_else(|| {
            invalid("An iOS device is physical or a simulator; an Android device is physical or an emulator.", "kind")
        })
}

/// Whether an access key is named at any depth.
fn holds_access_key(key: &str, value: &Value) -> bool {
    fn within(value: &Value) -> bool {
        match value {
            Value::Object(entries) => entries.iter().any(|(key, value)| holds_access_key(key, value)),
            Value::Array(values) => values.iter().any(within),
            _ => false,
        }
    }
    key.to_lowercase().replace('_', "").ends_with("accesskey") || within(value)
}

/// A field and an extra option saying the same thing: which one wins would be a guess.
fn refuse_repeated_options(new: &NewAppiumDevice) -> TrailResult<()> {
    let mut repeated = HashSet::new();
    let fields: [(&str, bool, &str); 4] = [
        ("platformName", true, "platform"),
        ("deviceName", new.model.is_some(), "model"),
        ("platformVersion", new.os_version.is_some(), "OS version"),
        ("app", new.app.is_some(), "app"),
    ];
    let plain = |key: &str| key.strip_prefix("appium:").unwrap_or(key).to_owned();
    let nested = new.capabilities.values().filter_map(Value::as_object).flat_map(Map::keys);
    if new.capabilities.iter().any(|(key, value)| holds_access_key(key, value)) {
        return Err(invalid(
            "Do not put the access key in the extra capabilities: it belongs to the saved server.",
            "capabilities",
        ));
    }
    for key in new.capabilities.keys().chain(nested) {
        let key_name = plain(key);
        if let Some((_, _, field)) = fields.iter().find(|(option, given, _)| *given && *option == key_name) {
            repeated.insert(format!("{key} (also given as the {field})"));
        }
    }
    if repeated.is_empty() {
        return Ok(());
    }
    let mut repeated: Vec<String> = repeated.into_iter().collect();
    repeated.sort();
    Err(invalid(
        &format!("The same capability is given twice. Remove it from the extra capabilities: {}.", repeated.join(", ")),
        "capabilities",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn this_computer_is_recognized_however_it_is_written() {
        let here = ["localhost", "LOCALHOST.", "a.localhost", "127.0.0.2", "[::1]", "[::ffff:127.0.0.1]", "0.0.0.0"];
        for host in here {
            assert!(is_this_computer(&Url::parse(&format!("http://{host}:4723")).unwrap()), "{host}");
        }
        if let Some(name) = trail_host::local_host_name() {
            assert!(is_this_computer(&Url::parse(&format!("http://{name}:4723")).unwrap()));
        }
        for host in ["example.com", "192.0.2.10", "localhost.example.com"] {
            assert!(!is_this_computer(&Url::parse(&format!("http://{host}:4723")).unwrap()), "{host}");
        }
    }
}
