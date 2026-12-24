//! Language and region of a physical iPhone over lockdown, and its time zone, read only (ABI 17). No tunnel and no
//! Session: like the
//! other lockdown calls, a short lockdown round trip by UDID and transport.
//!
//! The device keeps the language (`Language`) and the region (`Locale`) in the `com.apple.international` domain and
//! the time zone (`TimeZone`) in the global domain. A write is accepted when the device is paired and unlocked; what
//! the system does with it is policy and lives in the daemon (a language change restarts SpringBoard about 5 s later).
//! The time zone is only read: iOS 27 accepts a `TimeZone` write (`rc 0`) and ignores it in every case (live), so there is no write for it.
//! Nothing here restarts, unlocks or switches any setting by itself.

use std::ffi::{CStr, c_char};

use idevice::services::lockdown::LockdownClient;

use crate::endpoints::Transport;
use crate::{LOCKDOWN_TIMEOUT, LockdownFailure, classify, connect_lockdown, json_string};

/// The lockdown domain of the language and region.
const INTERNATIONAL_DOMAIN: &str = "com.apple.international";

/// The JSON of what was read: a key the device did not answer is `null` and its cause goes to `issues`, never a silent
/// drop (the caller logs them).
fn values_json(
    language: Option<&str>,
    locale: Option<&str>,
    time_zone: Option<&str>,
    supported_locales: Option<&[String]>,
    supported_languages: Option<&[String]>,
    issues: &[String],
) -> String {
    let field = |name: &str, value: Option<&str>| {
        format!("\"{name}\":{}", value.map_or("null".to_string(), json_string))
    };
    let issues: Vec<String> = issues.iter().map(|issue| json_string(issue)).collect();
    let list = |items: Option<&[String]>| {
        items.map_or("null".to_string(), |items| {
            format!("[{}]", items.iter().map(|item| json_string(item)).collect::<Vec<_>>().join(","))
        })
    };
    let supported = list(supported_locales);
    let languages = list(supported_languages);
    format!(
        "{{{},{},{},\"SupportedLocales\":{supported},\"SupportedLanguages\":{languages},\"issues\":[{}]}}",
        field("Language", language),
        field("Locale", locale),
        field("TimeZone", time_zone),
        issues.join(",")
    )
}

fn envelope(result: Result<String, LockdownFailure>) -> *mut c_char {
    let json = match result {
        Ok(values) => format!(r#"{{"ok":true,"values":{values},"error":null}}"#),
        Err((kind, message)) => format!(
            r#"{{"ok":false,"values":null,"error":{{"kind":"{kind}","message":{}}}}}"#,
            json_string(&message)
        ),
    };
    crate::c_string_into_raw(json)
}

fn block_on<F>(label: &str, future: F) -> Result<String, LockdownFailure>
where
    F: std::future::Future<Output = Result<String, LockdownFailure>>,
{
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| ("other", format!("runtime: {error}")))?;
    runtime.block_on(async {
        match tokio::time::timeout(LOCKDOWN_TIMEOUT, future).await {
            Ok(result) => result,
            Err(_) => Err(("other", format!("lockdown {label} timed out; the outcome is unknown (a write may have applied in part)"))),
        }
    })
}

/// One string key, or `None` with its cause in `issues`.
async fn read_string(
    lockdown: &mut LockdownClient,
    key: &'static str,
    domain: Option<&'static str>,
    issues: &mut Vec<String>,
) -> Option<String> {
    match lockdown.get_value(Some(key), domain).await {
        Ok(value) => {
            let text = value.as_string().map(str::to_string);
            if text.is_none() {
                issues.push(format!("{key}: not a string ({value:?})"));
            }
            text
        }
        Err(error) => {
            issues.push(format!("{key}: {error:?}"));
            None
        }
    }
}

/// A list the device offers: `SupportedLocales` (the only values a `Locale` write takes: `pt_US` and
/// `pt_BR@rg=ususzzzz` are refused with `SetProhibited`, `en_BR` is taken) or `SupportedLanguages` (the only values a
/// `Language` write takes: `it`, not `it-IT`).
async fn read_list(lockdown: &mut LockdownClient, key: &'static str, issues: &mut Vec<String>) -> Option<Vec<String>> {
    match lockdown.get_value(Some(key), Some(INTERNATIONAL_DOMAIN)).await {
        Ok(value) => match value.as_array() {
            Some(items) => {
                let list: Vec<String> = items.iter().filter_map(|item| item.as_string().map(str::to_string)).collect();
                if list.len() != items.len() {
                    issues.push(format!("{key}: {} of {} items are not strings", items.len() - list.len(), items.len()));
                }
                // An empty list is a device that does not say, not one that offers nothing.
                if list.is_empty() {
                    issues.push(format!("{key}: empty"));
                    None
                } else {
                    Some(list)
                }
            }
            None => {
                issues.push(format!("{key}: not an array ({value:?})"));
                None
            }
        },
        Err(error) => {
            issues.push(format!("{key}: {error:?}"));
            None
        }
    }
}

async fn read_values(udid: &str, transport: Transport) -> Result<String, LockdownFailure> {
    let mut lockdown = connect_lockdown(udid, transport).await?;
    let mut issues = Vec::new();
    let language = read_string(&mut lockdown, "Language", Some(INTERNATIONAL_DOMAIN), &mut issues).await;
    let locale = read_string(&mut lockdown, "Locale", Some(INTERNATIONAL_DOMAIN), &mut issues).await;
    let time_zone = read_string(&mut lockdown, "TimeZone", None, &mut issues).await;
    let supported = read_list(&mut lockdown, "SupportedLocales", &mut issues).await;
    let supported_languages = read_list(&mut lockdown, "SupportedLanguages", &mut issues).await;
    if let Err(error) = lockdown.stop_session().await {
        issues.push(format!("stop_session: {error:?}"));
    }
    Ok(values_json(language.as_deref(), locale.as_deref(), time_zone.as_deref(), supported.as_deref(), supported_languages.as_deref(), &issues))
}

async fn write_values(udid: &str, transport: Transport, language: Option<String>, locale: Option<String>) -> Result<String, LockdownFailure> {
    let mut lockdown = connect_lockdown(udid, transport).await?;
    let writes = [("Language", language), ("Locale", locale)];
    for (key, value) in writes {
        let Some(value) = value else { continue };
        lockdown
            .set_value(key, plist::Value::String(value), Some(INTERNATIONAL_DOMAIN))
            .await
            .map_err(|error| write_failure(&error))?;
    }
    // Best effort: the connection is dropped right after either way.
    let _ = lockdown.stop_session().await;
    Ok("{}".to_string())
}

/// How a write error is told: any error the device itself answers with (`UnknownErrorType`, such as `SetProhibited`
/// for a value it does not take) is `refused`, so the daemon tells it apart from a lost link; the rest is classified like every other lockdown error.
fn write_failure(error: &idevice::IdeviceError) -> LockdownFailure {
    match error {
        idevice::IdeviceError::UnknownErrorType(code) => ("refused", format!("the iPhone refused the change: {code}")),
        other => classify(other),
    }
}

/// Reads the language, region and time zone of `udid` over `transport`, as a malloc'd JSON string:
/// `{"ok":true,"values":{"Language":s|null,"Locale":s|null,"TimeZone":s|null,"SupportedLocales":[s]|null,"issues":[s]},"error":null}` or
/// `{"ok":false,"values":null,"error":{"kind":"untrusted|locked|not_found|other","message":"..."}}`.
/// Free the result with `trail_idevice_string_free`. Returns null only for an invalid `udid` pointer.
///
/// # Safety
/// `udid` must be null or a valid NUL-terminated C string. `transport`: 0 = USB, otherwise network.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_lockdown_regional_json(udid: *const c_char, transport: u32) -> *mut c_char {
    let Some(udid) = (unsafe { text(udid) }) else {
        return std::ptr::null_mut();
    };
    envelope(block_on("regional read", read_values(udid, Transport::from_abi(transport))))
}

/// Writes the given language (`Language`, e.g. `pt-BR`) and region (`Locale`, e.g. `pt_BR`) of `udid`; a NULL argument
/// is left unchanged. Returns a malloc'd JSON string
/// `{"ok":true,"values":{},"error":null}` or the error envelope of `trail_idevice_lockdown_regional_json`. The device
/// accepting the write is not the system applying it: read again to know. Free the result with
/// `trail_idevice_string_free`. Returns null only for an invalid `udid` pointer or an argument that is not UTF-8.
///
/// # Safety
/// `udid` must be a valid NUL-terminated C string; the other arguments null or valid NUL-terminated C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_lockdown_regional_set_json(
    udid: *const c_char,
    transport: u32,
    language: *const c_char,
    locale: *const c_char,
) -> *mut c_char {
    let Some(udid) = (unsafe { text(udid) }) else {
        return std::ptr::null_mut();
    };
    let optional = |pointer: *const c_char| -> Result<Option<String>, ()> {
        if pointer.is_null() {
            return Ok(None);
        }
        unsafe { text(pointer) }.map(|value| Some(value.to_string())).ok_or(())
    };
    let (Ok(language), Ok(locale)) = (optional(language), optional(locale)) else {
        return std::ptr::null_mut();
    };
    envelope(block_on("regional write", write_values(udid, Transport::from_abi(transport), language, locale)))
}

unsafe fn text<'a>(pointer: *const c_char) -> Option<&'a str> {
    if pointer.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(pointer) }.to_str().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn values_are_json_and_a_missing_key_is_null_with_its_cause() {
        let json = values_json(Some("pt-BR"), None, Some("America/Sao_Paulo"), Some(&["pt_BR".to_string()]), Some(&["pt-BR".to_string(), "it".to_string()]), &["Locale: boom \"x\"".to_string()]);
        let parsed: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed["Language"], "pt-BR");
        assert_eq!(parsed["Locale"], serde_json::Value::Null);
        assert_eq!(parsed["TimeZone"], "America/Sao_Paulo");
        assert_eq!(parsed["SupportedLocales"][0], "pt_BR");
        assert_eq!(parsed["SupportedLanguages"][1], "it");
        assert_eq!(parsed["issues"][0], "Locale: boom \"x\"");
    }

    #[test]
    fn the_devices_own_refusal_is_told_apart_from_a_lost_link() {
        let refused = idevice::IdeviceError::UnknownErrorType("SetProhibited".to_string());
        assert_eq!(write_failure(&refused).0, "refused");
        assert_eq!(write_failure(&idevice::IdeviceError::DeviceNotFound).0, "not_found");
    }

    #[test]
    fn a_null_udid_is_null_and_a_null_change_is_left_alone() {
        assert!(unsafe { trail_idevice_lockdown_regional_json(std::ptr::null(), 0) }.is_null());
        assert!(
            unsafe {
                trail_idevice_lockdown_regional_set_json(
                    std::ptr::null(),
                    0,
                    std::ptr::null(),
                    std::ptr::null(),
                )
            }
            .is_null()
        );
    }

    /// Live check against a paired iPhone: `TRAIL_LIVE_UDID=<udid> cargo test -- --ignored regional_live`.
    /// Writes `TRAIL_LIVE_LOCALE` (default: the region it already has, so nothing changes) and reads it back.
    #[test]
    #[ignore = "needs a paired iPhone"]
    fn regional_live_round_trip() {
        let udid = std::env::var("TRAIL_LIVE_UDID").expect("TRAIL_LIVE_UDID");
        let read = block_on("read", read_values(&udid, Transport::Usb)).expect("read");
        println!("read: {read}");
        let parsed: serde_json::Value = serde_json::from_str(&read).unwrap();
        let locale = std::env::var("TRAIL_LIVE_LOCALE")
            .unwrap_or_else(|_| parsed["Locale"].as_str().expect("Locale").to_string());
        let wrote = block_on("write", write_values(&udid, Transport::Usb, None, Some(locale)));
        println!("write: {wrote:?}");
        wrote.expect("write");
    }
}
