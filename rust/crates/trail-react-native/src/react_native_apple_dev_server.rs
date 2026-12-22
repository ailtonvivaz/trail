use crate::log::LOG;
use crate::urls;
use plist::{Dictionary, Value};
use trail_logging::LogValue;

const JS_LOCATION_KEY: &str = "RCT_jsLocation";
const EXPO_RECENT_APPS_KEY: &str = "expo.devlauncher.recentlyopenedapps";
const DEFAULT_PORT: u16 = 8081;

/// The Metro port a React Native app on an Apple device says it uses, read from its own
/// preferences (`Library/Preferences/<bundle id>.plist` in the app's data container).
///
/// Two writers:
/// - React Native's dev menu "Configure Bundler" writes `RCT_jsLocation` (`host:port`).
/// - Expo's dev launcher keeps `expo.devlauncher.recentlyopenedapps`, one entry per dev server URL
///   with the time it was opened (`http://192.0.2.104:8081`).
///
/// Neither present: the app uses the address it was built with (`ip.txt`, `RCT_METRO_PORT`), which
/// the preferences do not say; the caller then looks at the host's live JavaScript servers.
pub struct ReactNativeAppleDevServer;

impl ReactNativeAppleDevServer {
    /// The port, or `None` when the preferences name no dev server (or are not a property list).
    pub fn port(preferences: &[u8]) -> Option<u16> {
        let plist: Value = match plist::from_bytes(preferences) {
            Ok(plist) => plist,
            Err(error) => {
                LOG.debug("React Native preferences unreadable", &[("cause", LogValue::private(&error))]);
                return None;
            }
        };
        let defaults = plist.as_dictionary()?;
        if let Some(port) = defaults.get(JS_LOCATION_KEY).and_then(Value::as_string).and_then(js_location_port) {
            return Some(port);
        }
        newest_port(defaults.get(EXPO_RECENT_APPS_KEY)?.as_dictionary()?)
    }
}

/// `192.168.0.4:8082` → 8082; a host alone is the default port.
fn js_location_port(location: &str) -> Option<u16> {
    let value = location.trim();
    if value.is_empty() {
        return None;
    }
    let url = if value.contains("://") { value.to_owned() } else { format!("http://{value}") };
    urls::parse(&url).map(|parts| parts.port.unwrap_or(DEFAULT_PORT))
}

/// The port of the dev server opened last.
fn newest_port(recently_opened: &Dictionary) -> Option<u16> {
    let mut entries: Vec<(&String, &Value)> = recently_opened.iter().collect();
    // Sorted, so entries without a timestamp resolve the same way every time.
    entries.sort_by(|a, b| a.0.cmp(b.0));
    let mut newest: Option<(f64, u16)> = None;
    for (key, value) in entries {
        let entry = value.as_dictionary();
        let url = entry.and_then(|entry| entry.get("url")?.as_string()).unwrap_or(key);
        let Some(parts) = urls::parse(url) else { continue };
        let port = parts.port.unwrap_or(if parts.scheme == "https" { 443 } else { 80 });
        let timestamp = entry
            .and_then(|entry| entry.get("timestamp"))
            .and_then(|value| {
                value.as_real().or_else(|| value.as_signed_integer().map(|number| number as f64))
            })
            .unwrap_or(0.0);
        if newest.is_none_or(|(latest, _)| timestamp > latest) {
            newest = Some((timestamp, port));
        }
    }
    newest.map(|(_, port)| port)
}
