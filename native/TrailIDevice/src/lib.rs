//! Trail's physical iPhone transport over the vendored `idevice` crate (`native/vendor/idevice`, MIT, Jackson Coxson, with the
//! device-hub-ios patch, MIT), used by `rust/crates/trail-ios-device-idevice`.
//!
//! Its functions keep a C shape: null-safe pointers in, and strings out that are freed through
//! `trail_idevice_string_free`.

use std::ffi::{CStr, CString, c_char};
use std::time::Duration;

use idevice::IdeviceError;
use idevice::IdeviceService;
use idevice::services::lockdown::LockdownClient;

use crate::endpoints::{Transport, provider_for};

mod activity_tap;
mod capture;
mod ddi;
mod endpoints;
mod generation;
mod hid;
mod log_share;
mod logs;
mod media;
mod partial_file;
mod presence;
mod regional;
mod restart;
mod regional_watch;
mod remote_ax;
mod tools;
mod tools_backoff;
mod tools_channel;
mod tools_clipboard;
mod tools_config;
mod tools_foreground;
mod tools_http;
mod tools_install;
mod tools_location;
mod tools_notify;
mod tools_perf;
mod tools_process;
pub use ddi::*;
pub use endpoints::*;
pub use generation::*;
pub use hid::*;
pub use logs::*;
pub use media::*;
pub use presence::*;
pub use regional::*;
pub use restart::*;
pub use regional_watch::*;
pub use remote_ax::*;
pub use tools::*;
pub use tools_clipboard::*;
pub use tools_config::*;
pub use tools_http::*;
pub use tools_install::*;
pub use tools_location::*;
pub use tools_perf::*;

/// Version of this library's interface; `trail-ios-device-idevice` refuses to run against a different one.
pub const TRAIL_IDEVICE_ABI_VERSION: u32 = 23;

/// The interface version this library implements.
#[unsafe(no_mangle)]
pub extern "C" fn trail_idevice_abi_version() -> u32 {
    TRAIL_IDEVICE_ABI_VERSION
}

/// Human-readable build identity: crate version plus the vendored idevice base. Static, never freed.
#[unsafe(no_mangle)]
pub extern "C" fn trail_idevice_build_identity() -> *const c_char {
    static IDENTITY: &CStr = c"trail-idevice 0.1.0 (idevice v0.1.68 + device-hub patch + trail patch)";
    IDENTITY.as_ptr()
}

/// Whole-call budget for one lockdown read. A locked or half-asleep device over Wi-Fi can stall a TLS
/// handshake for a long time; discovery must not.
const LOCKDOWN_TIMEOUT: Duration = Duration::from_secs(10);

/// Frees a string returned by this library (`trail_idevice_lockdown_values_json`). Null is a no-op.
///
/// # Safety
/// `ptr` must be null or a pointer previously returned by this library and not freed yet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(unsafe { CString::from_raw(ptr) });
    }
}

/// Reads the lockdown values discovery needs for `udid` over `transport` (0 = USB, otherwise network), as a malloc'd JSON string:
/// `{"ok":true,"values":{DeviceName,ProductType,ProductVersion,PasswordProtected,DeveloperModeStatus,EnableWifiConnections,EnableWifiDebugging,BootSessionID,Language,Locale},"error":null}`
/// (`BootSessionID`: string, changes on every reboot; `Language`/`Locale`: strings from the
/// `com.apple.international` domain; each of the three is `null` when the device does not report it,
/// never a failure)
/// or `{"ok":false,"values":null,"error":{"kind":"untrusted|not_found|other","message":"..."}}`.
/// Free the result with `trail_idevice_string_free`. Returns null only for an invalid `udid` pointer.
///
/// # Safety
/// `udid` must be null or a valid NUL-terminated C string. `transport`: 0 = USB, otherwise network.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_lockdown_values_json(udid: *const c_char, transport: u32) -> *mut c_char {
    let transport = Transport::from_abi(transport);
    if udid.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(udid) = unsafe { CStr::from_ptr(udid) }.to_str() else {
        return std::ptr::null_mut();
    };
    let json = match read_lockdown_values(udid, transport) {
        Ok(values) => format!(r#"{{"ok":true,"values":{values},"error":null}}"#),
        Err((kind, message)) => format!(
            r#"{{"ok":false,"values":null,"error":{{"kind":"{kind}","message":{}}}}}"#,
            json_string(&message)
        ),
    };
    crate::c_string_into_raw(json)
}

/// A C string for a callback or an out parameter. Text from the device or an error can hold a NUL (an
/// interior NUL makes `CString::new` fail); it is replaced by U+FFFD instead of dropping the whole text.
pub(crate) fn c_string(text: impl Into<Vec<u8>>) -> CString {
    let bytes: Vec<u8> = text.into();
    match CString::new(bytes) {
        Ok(text) => text,
        Err(error) => {
            let lossy = String::from_utf8_lossy(&error.into_vec()).replace('\0', "\u{FFFD}");
            CString::new(lossy).expect("every NUL was replaced")
        }
    }
}

/// `c_string` handed to the caller, who frees it with `trail_idevice_string_free`.
pub(crate) fn c_string_into_raw(text: impl Into<Vec<u8>>) -> *mut c_char {
    c_string(text).into_raw()
}

pub(crate) fn json_string(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

pub(crate) type LockdownFailure = (&'static str, String);

pub(crate) fn classify(error: &IdeviceError) -> LockdownFailure {
    let kind = match error {
        IdeviceError::InvalidHostID
        | IdeviceError::PairingDialogResponsePending
        | IdeviceError::UserDeniedPairing => "untrusted",
        // Lockdown refuses the session until the user unlocks the device; not a pairing problem.
        IdeviceError::PasswordProtected | IdeviceError::DeviceLocked => "locked",
        IdeviceError::DeviceNotFound | IdeviceError::NotFound => "not_found",
        _ => "other",
    };
    (kind, error.to_string())
}

fn read_lockdown_values(udid: &str, transport: Transport) -> Result<String, LockdownFailure> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| ("other", format!("runtime: {error}")))?;
    runtime.block_on(async {
        match tokio::time::timeout(LOCKDOWN_TIMEOUT, lockdown_values(udid, transport)).await {
            Ok(result) => result,
            Err(_) => Err(("other", "lockdown read timed out".to_string())),
        }
    })
}

async fn connect_lockdown(udid: &str, transport: Transport) -> Result<LockdownClient, LockdownFailure> {
    let provider = provider_for(udid, transport, "trail-discovery").await?;

    // No pairing record means this Mac was never trusted by the device.
    let pairing = provider
        .get_pairing_file()
        .await
        .map_err(|error| ("untrusted", format!("no pairing record: {error}")))?;

    let mut lockdown = LockdownClient::connect(&*provider)
        .await
        .map_err(|error| classify(&error))?;
    lockdown
        .start_session(&pairing)
        .await
        .map_err(|error| classify(&error))?;
    Ok(lockdown)
}

async fn lockdown_values(udid: &str, transport: Transport) -> Result<String, LockdownFailure> {
    let mut lockdown = connect_lockdown(udid, transport).await?;

    let mut fields = Vec::new();
    for key in ["DeviceName", "ProductType", "ProductVersion"] {
        let value = lockdown
            .get_value(Some(key), None)
            .await
            .map_err(|error| classify(&error))?;
        let rendered = value.as_string().map_or("null".to_string(), json_string);
        fields.push(format!("\"{key}\":{rendered}"));
    }
    let password_protected = lockdown
        .get_value(Some("PasswordProtected"), None)
        .await
        .ok()
        .and_then(|value| value.as_boolean());
    fields.push(format!(
        "\"PasswordProtected\":{}",
        password_protected.map_or("null".to_string(), |value| value.to_string())
    ));
    let developer_mode = lockdown
        .get_value(Some("DeveloperModeStatus"), Some("com.apple.security.mac.amfi"))
        .await
        .ok()
        .and_then(|value| value.as_boolean());
    fields.push(format!(
        "\"DeveloperModeStatus\":{}",
        developer_mode.map_or("null".to_string(), |value| value.to_string())
    ));
    for key in WIRELESS_KEYS {
        // Read only (the doctor's `wifi_connections`); a missing value is null, never a failure.
        let value = lockdown
            .get_value(Some(key), Some(WIRELESS_DOMAIN))
            .await
            .ok()
            .and_then(|value| value.as_boolean());
        fields.push(format!("\"{key}\":{}", value.map_or("null".to_string(), |value| value.to_string())));
    }
    for (key, domain) in OPTIONAL_STRING_VALUES {
        // A missing or non-string value is null, never a failure.
        let value = lockdown
            .get_value(Some(key), domain)
            .await
            .ok()
            .and_then(|value| value.as_string().map(str::to_string));
        fields.push(optional_string_field(key, value.as_deref()));
    }
    // Best effort: drop the session politely; the connection is dropped right after either way.
    let _ = lockdown.stop_session().await;
    Ok(format!("{{{}}}", fields.join(",")))
}

/// Optional string values of `trail_idevice_lockdown_values_json`: `(key, domain)`.
const OPTIONAL_STRING_VALUES: [(&str, Option<&str>); 3] = [
    ("BootSessionID", None),
    ("Language", Some(INTERNATIONAL_DOMAIN)),
    ("Locale", Some(INTERNATIONAL_DOMAIN)),
];

/// The lockdown domain of the device's language and region settings.
const INTERNATIONAL_DOMAIN: &str = "com.apple.international";

fn optional_string_field(key: &str, value: Option<&str>) -> String {
    format!("\"{key}\":{}", value.map_or("null".to_string(), json_string))
}

/// The lockdown domain that carries the screen's size and scale.
const DISPLAY_DOMAIN: &str = "com.apple.mobile.iTunes";

/// The lockdown domain of the device's Wi-Fi settings for a paired computer.
const WIRELESS_DOMAIN: &str = "com.apple.mobile.wireless_lockdown";

/// The two switches that let this Mac reach the device over Wi-Fi once the cable is gone:
/// `EnableWifiConnections` is Finder's "Show this iPhone when on Wi-Fi" (usbmuxd lists the device
/// on the network), `EnableWifiDebugging` is Xcode's "Connect via network" (developer services).
const WIRELESS_KEYS: [&str; 2] = ["EnableWifiConnections", "EnableWifiDebugging"];

/// Turns on, for this Mac, the device's Wi-Fi switches that are off (`WIRELESS_KEYS`), as a
/// malloc'd JSON string:
/// `{"ok":true,"values":{"before":{"EnableWifiConnections":b|null,...},"enabled":["..."]},"error":null}` or
/// `{"ok":false,"values":null,"error":{"kind":"untrusted|locked|not_found|other","message":"..."}}`.
/// A switch already on is left alone. Free the result with `trail_idevice_string_free`. Returns null
/// only for an invalid `udid` pointer.
///
/// # Safety
/// `udid` must be null or a valid NUL-terminated C string. `transport`: 0 = USB, otherwise network.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_lockdown_enable_wifi_json(udid: *const c_char, transport: u32) -> *mut c_char {
    let transport = Transport::from_abi(transport);
    if udid.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(udid) = unsafe { CStr::from_ptr(udid) }.to_str() else {
        return std::ptr::null_mut();
    };
    let result = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| ("other", format!("runtime: {error}")))
        .and_then(|runtime| {
            runtime.block_on(async {
                match tokio::time::timeout(LOCKDOWN_TIMEOUT, enable_wifi(udid, transport)).await {
                    Ok(result) => result,
                    Err(_) => Err(("other", "lockdown Wi-Fi switch timed out".to_string())),
                }
            })
        });
    let json = match result {
        Ok(values) => format!(r#"{{"ok":true,"values":{values},"error":null}}"#),
        Err((kind, message)) => format!(
            r#"{{"ok":false,"values":null,"error":{{"kind":"{kind}","message":{}}}}}"#,
            json_string(&message)
        ),
    };
    crate::c_string_into_raw(json)
}

async fn enable_wifi(udid: &str, transport: Transport) -> Result<String, LockdownFailure> {
    let mut lockdown = connect_lockdown(udid, transport).await?;
    let mut before = Vec::new();
    let mut enabled = Vec::new();
    for key in WIRELESS_KEYS {
        // A key the device never set reads as missing: it is off.
        let current = lockdown
            .get_value(Some(key), Some(WIRELESS_DOMAIN))
            .await
            .ok()
            .and_then(|value| value.as_boolean());
        before.push(format!(
            "\"{key}\":{}",
            current.map_or("null".to_string(), |value| value.to_string())
        ));
        if current != Some(true) {
            lockdown
                .set_value(key, plist::Value::Boolean(true), Some(WIRELESS_DOMAIN))
                .await
                .map_err(|error| classify(&error))?;
            enabled.push(json_string(key));
        }
    }
    // Best effort: the connection is dropped right after either way.
    let _ = lockdown.stop_session().await;
    Ok(format!(
        "{{\"before\":{{{}}},\"enabled\":[{}]}}",
        before.join(","),
        enabled.join(",")
    ))
}

/// Reads the screen size (`ScreenWidth`, `ScreenHeight`, pixels, portrait) and `ScreenScaleFactor` of `udid` from
/// the `com.apple.mobile.iTunes` lockdown domain, as a malloc'd JSON string:
/// `{"ok":true,"values":{"ScreenWidth":n|null,"ScreenHeight":n|null,"ScreenScaleFactor":x|null},"error":null}` or
/// `{"ok":false,"values":null,"error":{"kind":"untrusted|locked|not_found|other","message":"..."}}`.
/// Free the result with `trail_idevice_string_free`. Returns null only for an invalid `udid` pointer.
///
/// # Safety
/// `udid` must be null or a valid NUL-terminated C string. `transport`: 0 = USB, otherwise network.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_lockdown_display_json(udid: *const c_char, transport: u32) -> *mut c_char {
    let transport = Transport::from_abi(transport);
    if udid.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(udid) = unsafe { CStr::from_ptr(udid) }.to_str() else {
        return std::ptr::null_mut();
    };
    let json = match read_display_values(udid, transport) {
        Ok(values) => format!(r#"{{"ok":true,"values":{values},"error":null}}"#),
        Err((kind, message)) => format!(
            r#"{{"ok":false,"values":null,"error":{{"kind":"{kind}","message":{}}}}}"#,
            json_string(&message)
        ),
    };
    crate::c_string_into_raw(json)
}

fn read_display_values(udid: &str, transport: Transport) -> Result<String, LockdownFailure> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| ("other", format!("runtime: {error}")))?;
    runtime.block_on(async {
        match tokio::time::timeout(LOCKDOWN_TIMEOUT, display_values(udid, transport)).await {
            Ok(result) => result,
            Err(_) => Err(("other", "lockdown read timed out".to_string())),
        }
    })
}

async fn display_values(udid: &str, transport: Transport) -> Result<String, LockdownFailure> {
    let mut lockdown = connect_lockdown(udid, transport).await?;
    let mut fields = Vec::new();
    // Why a key came back null, for the caller's debug log (never a silent drop).
    let mut issues = Vec::new();
    for key in ["ScreenWidth", "ScreenHeight", "ScreenScaleFactor"] {
        // A key the device does not have is null, not a failure: the caller says what is missing.
        let value = match lockdown.get_value(Some(key), Some(DISPLAY_DOMAIN)).await {
            Ok(value) => {
                let number = value
                    .as_real()
                    .or_else(|| value.as_unsigned_integer().map(|integer| integer as f64));
                if number.is_none() {
                    issues.push(json_string(&format!("{key}: not a number ({value:?})")));
                }
                number
            }
            Err(error) => {
                issues.push(json_string(&format!("{key}: {error:?}")));
                None
            }
        };
        fields.push(format!("\"{key}\":{}", value.map_or("null".to_string(), |value| value.to_string())));
    }
    // Best effort: the connection is dropped right after either way; a failed stop is reported too.
    if let Err(error) = lockdown.stop_session().await {
        issues.push(json_string(&format!("stop_session: {error:?}")));
    }
    fields.push(format!("\"issues\":[{}]", issues.join(",")));
    Ok(format!("{{{}}}", fields.join(",")))
}

/// Frees bytes returned by this library (`trail_idevice_generation_screenshot`). Null is a no-op.
///
/// # Safety
/// `ptr`/`len` must be exactly what the library returned and not freed yet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_bytes_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn c_string_replaces_a_nul_instead_of_dropping_the_text() {
        assert_eq!(c_string("plain").to_str().unwrap(), "plain");
        assert_eq!(c_string("a\0b\0").to_str().unwrap(), "a\u{FFFD}b\u{FFFD}");
        let raw = c_string_into_raw("x\0y");
        assert!(!raw.is_null());
        drop(unsafe { CString::from_raw(raw) });
    }

    use super::*;
    use tokio::io::AsyncWriteExt as _;

    #[test]
    fn optional_string_field_renders_value_or_null() {
        assert_eq!(optional_string_field("BootSessionID", Some("AB-12")), r#""BootSessionID":"AB-12""#);
        assert_eq!(optional_string_field("Locale", None), r#""Locale":null"#);
        assert_eq!(optional_string_field("Language", Some("a\"b")), r#""Language":"a\"b""#);
    }

    /// What `classify` makes of a lockdown answer that carries `error`.
    async fn refusal(error: &str) -> LockdownFailure {
        let mut answer = Vec::new();
        plist::Value::Dictionary(plist::Dictionary::from_iter([("Error", error)])).to_writer_xml(&mut answer).unwrap();
        let (mut device, host) = tokio::io::duplex(64 * 1024);
        device.write_all(&(answer.len() as u32).to_be_bytes()).await.unwrap();
        device.write_all(&answer).await.unwrap();
        let mut lockdown = LockdownClient::new(idevice::Idevice::new(Box::new(host), "test"));
        classify(&lockdown.get_value(Some("DeviceName"), None).await.unwrap_err())
    }

    #[tokio::test]
    async fn a_lockdown_refusal_keeps_its_kind_and_sentence() {
        let refused = |kind, sentence: &str| (kind, sentence.to_string());
        assert_eq!(refusal("PasswordProtected").await, refused("locked", "device is locked"));
        assert_eq!(refusal("UserDeniedPairing").await, refused("untrusted", "user denied pairing trust"));
        assert_eq!(refusal("PairingDialogResponsePending").await, refused("untrusted", "pairing trust dialog pending"));
    }
}
