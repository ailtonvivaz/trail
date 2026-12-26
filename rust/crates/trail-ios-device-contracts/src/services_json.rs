//! The JSON the device library answers for the device tools (`trail_idevice_generation_apps_json`,
//! …), decoded. Pure, so it is tested without the library.

use std::collections::HashMap;

use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value};

use crate::{
    IosDeviceAppDetails, IosDeviceAppIcon, IosDeviceChannelEvent, IosDeviceClipboardSnapshot,
    IosDeviceConfigurationSetting, IosDeviceConfigurationSnapshot, IosDeviceForegroundProcess, IosDeviceInstalledApp,
    IosDeviceLaunchedProcess, IosDeviceNotification, IosDeviceProcess, IosDeviceProcessTermination,
    IosDeviceServiceFailure, IosDeviceSignalDelivery,
};

#[derive(Deserialize)]
struct ErrorBody {
    kind: String,
    message: String,
    /// `alive` | `lost`: the library's proof of the tunnel after it dropped a service link; absent
    /// when nothing was probed.
    tunnel: Option<String>,
}

/// `{"ok":…,"error":…}`; the operation's own fields are its siblings.
#[derive(Deserialize)]
struct Reply {
    ok: bool,
    error: Option<ErrorBody>,
}

#[derive(Deserialize)]
struct NoFields {}

#[derive(Deserialize)]
struct AppsFields {
    apps: Vec<IosDeviceInstalledApp>,
}

#[derive(Deserialize)]
struct LaunchFields {
    launch: IosDeviceLaunchedProcess,
}

#[derive(Deserialize)]
struct ProcessesFields {
    processes: Vec<IosDeviceProcess>,
}

#[derive(Deserialize)]
struct ForegroundFields {
    processes: Vec<IosDeviceForegroundProcess>,
}

#[derive(Deserialize)]
struct SignalFields {
    signal: IosDeviceSignalDelivery,
}

#[derive(Deserialize)]
struct EntriesFields {
    entries: Vec<String>,
}

#[derive(Deserialize)]
struct Size {
    bytes: i64,
}

#[derive(Deserialize)]
struct ArchiveFields {
    archive: Size,
}

#[derive(Deserialize)]
struct PulledFields {
    pulled: Size,
}

#[derive(Deserialize)]
struct DetailsFields {
    details: IosDeviceAppDetails,
}

#[derive(Deserialize)]
struct IconFields {
    icon: Icon,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Icon {
    pixel_width: f64,
    pixel_height: f64,
    is_placeholder: bool,
}

#[derive(Deserialize)]
struct ClipboardFields {
    pasteboard: IosDeviceClipboardSnapshot,
}

#[derive(Deserialize)]
struct ConfigurationFields {
    settings: HashMap<String, Value>,
    unreadable: Option<HashMap<String, Unreadable>>,
}

#[derive(Deserialize)]
struct Unreadable {
    kind: Option<String>,
    message: Option<String>,
}

/// A JSON value re-encoded as text with sorted keys, so a setting's wire value survives a round trip.
/// A number that is a whole one has no fraction.
fn canonical(value: &Value) -> Value {
    const EXACT_INTEGER: f64 = 9_007_199_254_740_992.0;
    match value {
        Value::Number(number) => match number.as_f64() {
            Some(number) if number.fract() == 0.0 && number.abs() <= EXACT_INTEGER => Value::from(number as i64),
            _ => value.clone(),
        },
        Value::Array(values) => Value::Array(values.iter().map(canonical).collect()),
        Value::Object(object) => {
            let mut entries: Vec<_> = object.iter().collect();
            entries.sort_by(|left, right| left.0.cmp(right.0));
            Value::Object(entries.into_iter().map(|(key, value)| (key.clone(), canonical(value))).collect())
        }
        _ => value.clone(),
    }
}

/// `tunnel` is the library's proof after it dropped a service link (`"alive"` | `"lost"`); `lost`
/// beats the kind, anything else (`alive`, absent, unknown text) leaves the kind's own case.
fn failure(kind: Option<&str>, message: Option<&str>, tunnel: Option<&str>) -> IosDeviceServiceFailure {
    let message = message.unwrap_or("The physical device did not confirm the operation.").to_owned();
    if tunnel == Some("lost") {
        return IosDeviceServiceFailure::TunnelLost(message);
    }
    match kind {
        Some("unavailable") => IosDeviceServiceFailure::Unavailable(message),
        Some("refused") => IosDeviceServiceFailure::Refused(message),
        Some("timeout") => IosDeviceServiceFailure::Timeout(message),
        Some("backoff") => IosDeviceServiceFailure::BackingOff(message),
        Some("unsupported") => IosDeviceServiceFailure::Unsupported(message),
        Some("rejected") => IosDeviceServiceFailure::Rejected(message),
        _ => IosDeviceServiceFailure::Other(message),
    }
}

fn decode<Fields: DeserializeOwned>(data: &[u8], what: &str) -> Result<Fields, IosDeviceServiceFailure> {
    let unreadable = || IosDeviceServiceFailure::Other(format!("The {what} reply could not be read."));
    let value: Value = serde_json::from_slice(data).map_err(|_| unreadable())?;
    let reply = Reply::deserialize(&value).map_err(|_| unreadable())?;
    if !reply.ok {
        let error = reply.error.as_ref();
        return Err(failure(
            error.map(|error| error.kind.as_str()),
            error.map(|error| error.message.as_str()),
            error.and_then(|error| error.tunnel.as_deref()),
        ));
    }
    serde_json::from_value(value).map_err(|_| unreadable())
}

fn decode_event_value<T: DeserializeOwned>(data: &[u8], what: &str) -> Result<T, IosDeviceServiceFailure> {
    serde_json::from_slice(data)
        .map_err(|_| IosDeviceServiceFailure::Other(format!("The {what} event could not be read.")))
}

pub struct IosDeviceServicesJson;

impl IosDeviceServicesJson {
    /// An answer with no fields (uninstall, the generic invoke's `ok`, a channel close); fails on
    /// `ok: false`.
    pub fn decode_ack(data: &[u8]) -> Result<(), IosDeviceServiceFailure> {
        decode::<NoFields>(data, "acknowledgement").map(|_| ())
    }

    pub fn decode_apps(data: &[u8]) -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure> {
        Ok(decode::<AppsFields>(data, "app list")?.apps)
    }

    pub fn decode_launch(data: &[u8]) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure> {
        Ok(decode::<LaunchFields>(data, "launch")?.launch)
    }

    pub fn decode_processes(data: &[u8]) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure> {
        Ok(decode::<ProcessesFields>(data, "process list")?.processes)
    }

    pub fn decode_foreground_processes(
        data: &[u8],
    ) -> Result<Vec<IosDeviceForegroundProcess>, IosDeviceServiceFailure> {
        Ok(decode::<ForegroundFields>(data, "foreground process list")?.processes)
    }

    /// The value of a termination channel's `Element` event (not wrapped in `ok`/`error`).
    pub fn decode_termination(data: &[u8]) -> Result<IosDeviceProcessTermination, IosDeviceServiceFailure> {
        decode_event_value(data, "process termination")
    }

    /// The value of a notification channel's `Element` event.
    pub fn decode_notification(data: &[u8]) -> Result<IosDeviceNotification, IosDeviceServiceFailure> {
        decode_event_value(data, "notification")
    }

    pub fn decode_signal(data: &[u8]) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        Ok(decode::<SignalFields>(data, "signal")?.signal)
    }

    /// The icon of an answer plus the PNG bytes the library returned beside it; fails when the PNG is
    /// missing.
    pub fn decode_icon(data: &[u8], png: Option<Vec<u8>>) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure> {
        let icon = decode::<IconFields>(data, "icon")?.icon;
        let png = png
            .filter(|png| !png.is_empty())
            .ok_or_else(|| IosDeviceServiceFailure::Other("The icon reply carried no image.".into()))?;
        Ok(IosDeviceAppIcon {
            png,
            pixel_width: icon.pixel_width,
            pixel_height: icon.pixel_height,
            is_placeholder: icon.is_placeholder,
        })
    }

    pub fn decode_details(data: &[u8]) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure> {
        Ok(decode::<DetailsFields>(data, "app details")?.details)
    }

    pub fn decode_entries(data: &[u8]) -> Result<Vec<String>, IosDeviceServiceFailure> {
        Ok(decode::<EntriesFields>(data, "directory list")?.entries)
    }

    /// The size in bytes of a pulled file.
    pub fn decode_pulled(data: &[u8]) -> Result<i64, IosDeviceServiceFailure> {
        Ok(decode::<PulledFields>(data, "file pull")?.pulled.bytes)
    }

    /// The size in bytes of a written log archive.
    pub fn decode_archive(data: &[u8]) -> Result<i64, IosDeviceServiceFailure> {
        Ok(decode::<ArchiveFields>(data, "log archive")?.archive.bytes)
    }

    /// The general pasteboard of a read.
    pub fn decode_clipboard(data: &[u8]) -> Result<IosDeviceClipboardSnapshot, IosDeviceServiceFailure> {
        Ok(decode::<ClipboardFields>(data, "clipboard")?.pasteboard)
    }

    /// The settings of a configuration read. A setting the library names but this version does not
    /// know is dropped (a newer library); a value is kept as JSON text so it can be written back.
    pub fn decode_configuration(data: &[u8]) -> Result<IosDeviceConfigurationSnapshot, IosDeviceServiceFailure> {
        let fields = decode::<ConfigurationFields>(data, "settings")?;
        let values = fields
            .settings
            .iter()
            .filter_map(|(name, value)| {
                Some((IosDeviceConfigurationSetting::from_raw(name)?, canonical(value).to_string()))
            })
            .collect();
        let unreadable = fields
            .unreadable
            .unwrap_or_default()
            .into_iter()
            .filter_map(|(name, reason)| {
                let setting = IosDeviceConfigurationSetting::from_raw(&name)?;
                Some((setting, reason.message.or(reason.kind).unwrap_or_else(|| "unreadable".into())))
            })
            .collect();
        Ok(IosDeviceConfigurationSnapshot { values, unreadable })
    }

    /// One event of a channel; `None` when the text is not an event this version knows.
    pub fn decode_channel_event(data: &[u8]) -> Option<IosDeviceChannelEvent> {
        let object: Map<String, Value> = serde_json::from_slice(data).ok()?;
        match object.get("kind")?.as_str()? {
            "element" => Some(IosDeviceChannelEvent::Element(serde_json::to_vec(object.get("value")?).ok()?)),
            "ended" => {
                let Some(error) = object.get("error").and_then(Value::as_object) else {
                    return Some(IosDeviceChannelEvent::Ended(None));
                };
                let text = |key: &str| error.get(key).and_then(Value::as_str);
                Some(IosDeviceChannelEvent::Ended(Some(failure(text("kind"), text("message"), text("tunnel")))))
            }
            _ => None,
        }
    }
}
