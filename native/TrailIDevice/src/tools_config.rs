//! The device's appearance and accessibility settings over the generation's tunnel (T2-c, ABI 9), through the
//! vendored `ConfigurationServiceClient` (`com.apple.coredevice.configuration`, the service behind Xcode's
//! environment overrides). The set is closed: the daemon names a setting from an enum, the library validates it here,
//! and a setting the service does not have (bold text, button shapes, invert colors, display size) is not offered.
//!
//! Reads: `trail_idevice_generation_configuration_json` answers every readable setting at once; a setting the
//! device refuses or answers in a shape we cannot read is listed under `unreadable` with the reason instead of
//! failing the whole read. Increase Contrast has no getter in the service (write-only): it is never in `settings`.
//! Writes: `trail_idevice_generation_configuration_set_json(setting, value_json)`. The daemon keeps the original value
//! before the first write and puts the raw wire values back.
//!
//! Wire values of a setting (the daemon sends and reads exactly these):
//! `appearance` `"light"|"dark"`; `textSize` the service's size name (e.g. `"medium"`); `reduceMotion`,
//! `reduceTransparency`, `increaseContrast`, `showBorders` booleans; `colorFilter` `{"enabled":bool,
//! "filterType":s|null,"intensity":0.0...1.0|null}`.

use std::ffi::c_char;

use idevice::ReadWrite;
use idevice::core_device::{ConfigurationServiceClient, UserInterfaceStyle};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use serde_json::{Map, Value as Json, json};

use crate::generation::{EventSink, Failure, TrailIDeviceGeneration};
use crate::tools::{ToolOp, ToolOutput, failure, into_c, rejected, run_json, text};
use crate::tools_channel::{CALL_TIMEOUT, connect_service};

type Client = ConfigurationServiceClient<Box<dyn ReadWrite>>;

/// One write the service understands, already validated.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ConfigChange {
    Appearance(UserInterfaceStyle),
    TextSize(String),
    ReduceMotion(bool),
    ReduceTransparency(bool),
    IncreaseContrast(bool),
    ShowBorders(bool),
    ColorFilter { enabled: bool, filter_type: Option<String>, intensity: Option<f32> },
}

/// A `ConfigChange` from the setting's name and its JSON wire value.
pub(crate) fn parse_change(setting: &str, value_json: &str) -> Result<ConfigChange, String> {
    let value: Json = serde_json::from_str(value_json).map_err(|error| format!("the value is not JSON: {error}"))?;
    let flag = |value: &Json| value.as_bool().ok_or_else(|| format!("{setting} takes true or false"));
    match setting {
        "appearance" => match value.as_str() {
            Some("light") => Ok(ConfigChange::Appearance(UserInterfaceStyle::Light)),
            Some("dark") => Ok(ConfigChange::Appearance(UserInterfaceStyle::Dark)),
            _ => Err("appearance takes \"light\" or \"dark\"".to_string()),
        },
        "textSize" => match value.as_str().filter(|name| !name.is_empty()) {
            Some(name) => Ok(ConfigChange::TextSize(name.to_string())),
            None => Err("textSize takes the size name".to_string()),
        },
        "reduceMotion" => flag(&value).map(ConfigChange::ReduceMotion),
        "reduceTransparency" => flag(&value).map(ConfigChange::ReduceTransparency),
        "increaseContrast" => flag(&value).map(ConfigChange::IncreaseContrast),
        "showBorders" => flag(&value).map(ConfigChange::ShowBorders),
        "colorFilter" => {
            let object = value.as_object().ok_or("colorFilter takes an object")?;
            let enabled = object
                .get("enabled")
                .and_then(Json::as_bool)
                .ok_or("colorFilter needs a boolean \"enabled\"")?;
            let filter_type = match object.get("filterType") {
                None | Some(Json::Null) => None,
                Some(Json::String(name)) if !name.is_empty() => Some(name.clone()),
                Some(_) => return Err("colorFilter \"filterType\" must be a non-empty string".to_string()),
            };
            let intensity = match object.get("intensity") {
                None | Some(Json::Null) => None,
                Some(number) => {
                    let intensity = number.as_f64().ok_or("colorFilter \"intensity\" must be a number")?;
                    if !(0.0..=1.0).contains(&intensity) {
                        return Err("colorFilter \"intensity\" must be 0.0...1.0".to_string());
                    }
                    Some(intensity as f32)
                }
            };
            if enabled && filter_type.is_none() {
                return Err("an enabled colorFilter needs a \"filterType\"".to_string());
            }
            Ok(ConfigChange::ColorFilter { enabled, filter_type, intensity })
        }
        other => Err(format!("unknown setting {other}")),
    }
}

/// Whether a failure leaves the link unusable for the next read (the device never answered).
fn link_lost(failure: &Failure) -> bool {
    matches!(failure.0, "unavailable" | "timeout")
}

/// Reads one setting; a device refusal or unreadable shape goes to `unreadable`, a lost link ends the read.
async fn read_one<T>(
    name: &str,
    read: impl std::future::Future<Output = Result<T, idevice::IdeviceError>>,
    to_json: impl FnOnce(T) -> Json,
    settings: &mut Map<String, Json>,
    unreadable: &mut Map<String, Json>,
    events: &EventSink,
) -> Result<(), Failure> {
    match tokio::time::timeout(CALL_TIMEOUT, read).await {
        Ok(Ok(value)) => {
            settings.insert(name.to_string(), to_json(value));
            Ok(())
        }
        Ok(Err(error)) => {
            let reason = failure(&error);
            events.issue(format!("configuration read of {name} failed: {error}"));
            if link_lost(&reason) {
                return Err(reason);
            }
            unreadable.insert(name.to_string(), json!({"kind": reason.0, "message": reason.1}));
            Ok(())
        }
        Err(_) => Err(("timeout", format!("reading {name} timed out"))),
    }
}

/// Reads every readable setting of the service.
pub(crate) async fn read_all(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
) -> Result<ToolOutput, Failure> {
    let mut client: Client = connect_service(adapter, rsd, "the configuration service").await?;
    let mut settings = Map::new();
    let mut unreadable = Map::new();
    read_one(
        "appearance",
        client.get_user_interface_style(),
        |style| Json::String(style.as_str().to_string()),
        &mut settings,
        &mut unreadable,
        events,
    )
    .await?;
    read_one("textSize", client.get_device_text_size(), Json::String, &mut settings, &mut unreadable, events).await?;
    read_one("reduceMotion", client.get_reduce_motion(), Json::Bool, &mut settings, &mut unreadable, events).await?;
    read_one(
        "reduceTransparency",
        client.get_reduce_transparency(),
        Json::Bool,
        &mut settings,
        &mut unreadable,
        events,
    )
    .await?;
    read_one("showBorders", client.get_show_borders(), Json::Bool, &mut settings, &mut unreadable, events).await?;
    read_one(
        "colorFilter",
        client.get_color_filter(),
        |filter| json!({"enabled": filter.enabled, "filterType": filter.filter_type, "intensity": filter.intensity}),
        &mut settings,
        &mut unreadable,
        events,
    )
    .await?;
    Ok(ToolOutput::fields(json!({"settings": settings, "unreadable": unreadable})))
}

/// Writes one setting.
pub(crate) async fn apply(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    change: ConfigChange,
) -> Result<ToolOutput, Failure> {
    let mut client: Client = connect_service(adapter, rsd, "the configuration service").await?;
    let label = format!("{change:?}");
    let write = async {
        match change {
            ConfigChange::Appearance(style) => client.set_user_interface_style(style).await,
            ConfigChange::TextSize(name) => client.set_device_text_size(&name).await,
            ConfigChange::ReduceMotion(enabled) => client.set_reduce_motion(enabled).await,
            ConfigChange::ReduceTransparency(enabled) => client.set_reduce_transparency(enabled).await,
            ConfigChange::IncreaseContrast(enabled) => client.set_increase_contrast(enabled).await,
            ConfigChange::ShowBorders(enabled) => client.set_show_borders(enabled).await,
            ConfigChange::ColorFilter { enabled, filter_type, intensity } => {
                client.set_color_filter(enabled, filter_type.as_deref(), intensity).await
            }
        }
    };
    match tokio::time::timeout(CALL_TIMEOUT, write).await {
        Ok(Ok(())) => Ok(ToolOutput::fields(json!({}))),
        Ok(Err(error)) => {
            events.issue(format!("configuration write {label} failed: {error}"));
            Err(failure(&error))
        }
        Err(_) => Err(("timeout", "the configuration write timed out".to_string())),
    }
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Reads the appearance and accessibility settings as a malloc'd JSON string (free with
/// `trail_idevice_string_free`): `{"ok":true,"settings":{"appearance":"light|dark","textSize":"<size name>",
/// "reduceMotion":bool,"reduceTransparency":bool,"showBorders":bool,"colorFilter":{"enabled":bool,
/// "filterType":s|null,"intensity":n|null}},"unreadable":{"<setting>":{"kind","message"}},"error":null}`; a setting
/// the device refused is under `unreadable` and absent from `settings`. Increase Contrast has no getter. A lost
/// link is `{"ok":false,"error":{"kind":"unavailable|timeout|unsupported|other","message":"..."}}`. Blocks (bounded
/// to ~100 s). NULL only for a NULL handle.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_configuration_json(generation: *const TrailIDeviceGeneration) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    run_json(generation, ToolOp::ConfigRead)
}

/// Writes one setting. `setting`: `appearance` | `textSize` | `reduceMotion` | `reduceTransparency` |
/// `increaseContrast` | `showBorders` | `colorFilter`; `value_json` its JSON wire value (see the module doc). An
/// unknown setting or a value that does not fit it is `rejected`. `{"ok":true,"error":null}` or an error as
/// `trail_idevice_generation_configuration_json`. Blocks (bounded to ~25 s). NULL only for a NULL handle.
///
/// # Safety
/// `generation` null or live; `setting` and `value_json` valid C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_configuration_set_json(
    generation: *const TrailIDeviceGeneration,
    setting: *const c_char,
    value_json: *const c_char,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let (Some(setting), Some(value_json)) = (unsafe { text(setting) }, unsafe { text(value_json) }) else {
        return into_c(rejected("the setting and its value must be valid strings"));
    };
    match parse_change(setting, value_json) {
        Ok(change) => run_json(generation, ToolOp::ConfigSet { change }),
        Err(message) => into_c(rejected(message)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn toggles_take_booleans_only() {
        assert_eq!(parse_change("reduceMotion", "true"), Ok(ConfigChange::ReduceMotion(true)));
        assert_eq!(parse_change("reduceTransparency", "false"), Ok(ConfigChange::ReduceTransparency(false)));
        assert_eq!(parse_change("increaseContrast", "true"), Ok(ConfigChange::IncreaseContrast(true)));
        assert_eq!(parse_change("showBorders", "true"), Ok(ConfigChange::ShowBorders(true)));
        assert!(parse_change("reduceMotion", "\"on\"").is_err());
        assert!(parse_change("reduceMotion", "1").is_err());
    }

    #[test]
    fn appearance_and_text_size_take_their_names() {
        assert_eq!(parse_change("appearance", "\"dark\""), Ok(ConfigChange::Appearance(UserInterfaceStyle::Dark)));
        assert!(parse_change("appearance", "\"sepia\"").is_err());
        assert_eq!(parse_change("textSize", "\"medium\""), Ok(ConfigChange::TextSize("medium".into())));
        assert!(parse_change("textSize", "\"\"").is_err());
        assert!(parse_change("textSize", "3").is_err());
    }

    #[test]
    fn a_color_filter_needs_its_type_when_enabled() {
        assert_eq!(
            parse_change("colorFilter", r#"{"enabled":true,"filterType":"Protanopia","intensity":0.5}"#),
            Ok(ConfigChange::ColorFilter { enabled: true, filter_type: Some("Protanopia".into()), intensity: Some(0.5) })
        );
        assert_eq!(
            parse_change("colorFilter", r#"{"enabled":false}"#),
            Ok(ConfigChange::ColorFilter { enabled: false, filter_type: None, intensity: None })
        );
        assert!(parse_change("colorFilter", r#"{"enabled":true}"#).is_err());
        assert!(parse_change("colorFilter", r#"{"enabled":true,"filterType":"X","intensity":1.5}"#).is_err());
        assert!(parse_change("colorFilter", r#"{"filterType":"X"}"#).is_err());
        assert!(parse_change("colorFilter", "true").is_err());
    }

    #[test]
    fn an_unknown_setting_or_bad_json_is_refused() {
        assert!(parse_change("boldText", "true").unwrap_err().contains("unknown setting"));
        assert!(parse_change("reduceMotion", "tru").unwrap_err().contains("not JSON"));
    }

    #[test]
    fn only_a_lost_link_ends_a_read() {
        assert!(link_lost(&("unavailable", String::new())));
        assert!(link_lost(&("timeout", String::new())));
        assert!(!link_lost(&("refused", String::new())));
        assert!(!link_lost(&("other", String::new())));
    }
}
