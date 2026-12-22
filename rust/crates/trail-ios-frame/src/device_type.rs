//! Where a device's DeviceKit device type lives on disk, and how its plists are read.

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_logging::LogValue;

use crate::LOG;

/// The `.simdevicetype` bundle that carries a device's `profile.plist` (chrome identifier) and
/// `capabilities.plist` (displays), and the product family ("iPhone", "iPad") when the source
/// knows it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceTypeBundle {
    pub bundle_path: PathBuf,
    pub product_family: Option<String>,
}

/// Answers the device type bundle of one device; `None` when there is none (yet). The resolver
/// calls it again after a `None`, so a device whose type appears later gets its frame.
#[async_trait]
pub trait IosDeviceTypeSource: Send + Sync {
    async fn device_type(&self) -> TrailResult<Option<IosDeviceTypeBundle>>;
}

/// Reads one DeviceKit plist as JSON; `None` when it cannot be read.
#[async_trait]
pub trait IosDeviceKitPlistReading: Send + Sync {
    async fn json(&self, path: &Path, label: &'static str) -> TrailResult<Option<Vec<u8>>>;
}

/// `profile.plist` or `capabilities.plist` of a device type bundle.
pub(crate) fn resource(bundle: &Path, name: &str) -> PathBuf {
    bundle.join("Contents").join("Resources").join(name)
}

/// Reads the property list in this process.
#[derive(Debug, Clone, Copy, Default)]
pub struct FoundationIosDeviceKitPlistReader;

#[async_trait]
impl IosDeviceKitPlistReading for FoundationIosDeviceKitPlistReader {
    async fn json(&self, path: &Path, label: &'static str) -> TrailResult<Option<Vec<u8>>> {
        let path = path.to_path_buf();
        let read = tokio::task::spawn_blocking(move || read_as_json(&path, label)).await;
        Ok(read.unwrap_or_else(|error| {
            LOG.debug(
                "iOS DeviceKit plist read ended early",
                &[("label", LogValue::private(label)), ("error", LogValue::error(&error))],
            );
            None
        }))
    }
}

fn read_as_json(path: &Path, label: &'static str) -> Option<Vec<u8>> {
    let value = match plist::Value::from_file(path) {
        Ok(value) => value,
        Err(error) => {
            LOG.debug(
                "iOS DeviceKit plist could not be read",
                &[("label", LogValue::private(label)), ("error", LogValue::error(&error))],
            );
            return None;
        }
    };
    // A JSON document is a dictionary or an array at its root.
    let json =
        matches!(value, plist::Value::Dictionary(_) | plist::Value::Array(_)).then(|| json_value(value)).flatten();
    let Some(json) = json else {
        LOG.debug("iOS DeviceKit plist is not representable as JSON", &[("label", LogValue::private(label))]);
        return None;
    };
    match serde_json::to_vec(&json) {
        Ok(data) => Some(data),
        Err(error) => {
            LOG.debug(
                "iOS DeviceKit plist could not be read",
                &[("label", LogValue::private(label)), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}

/// `None` for data, dates, identifiers and non-finite numbers, which JSON does not have.
fn json_value(value: plist::Value) -> Option<serde_json::Value> {
    use serde_json::Value as Json;
    Some(match value {
        plist::Value::Array(items) => Json::Array(items.into_iter().map(json_value).collect::<Option<_>>()?),
        plist::Value::Dictionary(entries) => Json::Object(
            entries.into_iter().map(|(key, value)| Some((key, json_value(value)?))).collect::<Option<_>>()?,
        ),
        plist::Value::Boolean(value) => Json::Bool(value),
        plist::Value::String(value) => Json::String(value),
        plist::Value::Real(value) => Json::Number(serde_json::Number::from_f64(value)?),
        plist::Value::Integer(value) => match value.as_signed() {
            Some(value) => Json::Number(value.into()),
            None => Json::Number(value.as_unsigned()?.into()),
        },
        _ => return None,
    })
}
