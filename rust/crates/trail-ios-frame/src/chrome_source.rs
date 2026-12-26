//! Finding the chrome of a device type: its profile's identifier, its panels and its manifest.

use std::collections::HashMap;
use std::path::{Component, Path, PathBuf};

use serde::Deserialize;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::HardwareButton;

use crate::LOG;
use crate::button_placement::hardware_button_usages;
use crate::chrome_manifest::{
    DeviceKitButton, DeviceKitChromeManifest, DeviceKitRenderStrategy, is_safe_path_component,
};
use crate::device_type::{IosDeviceKitPlistReading, resource};
use crate::error::{FrameResult, IosDeviceFrameResolutionError};
use crate::frame_resolving::IosHardwareButtonUsage;
use crate::geometry::DeviceFrameNativeRadii;
use crate::resolver::on_render_queue;

pub const DEVICE_KIT_CHROME_ROOT: &str = "/Library/Developer/DeviceKit/Chrome";
const CHROME_IDENTIFIER_PREFIX: &str = "com.apple.dt.devicekit.chrome.";

/// The path without `.` and `..` parts, resolved by text alone.
pub(crate) fn standardized(path: &Path) -> PathBuf {
    let mut result = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                result.pop();
            }
            other => result.push(other),
        }
    }
    result
}

pub(crate) fn log_unavailable(device_udid: &str, reason: &str) {
    LOG.debug(
        "iOS DeviceKit frame unavailable",
        &[("udid", LogValue::id(device_udid)), ("reason", LogValue::private(reason))],
    );
}

fn decode<T: for<'de> Deserialize<'de>>(data: &[u8]) -> TrailResult<T> {
    serde_json::from_slice(data).map_err(|error| {
        LOG.debug("iOS DeviceKit document could not be decoded", &[("error", LogValue::error(&error))]);
        TrailError::new(TrailErrorCode::Internal, "The DeviceKit document could not be decoded.")
    })
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeviceTypeProfile {
    chrome_identifier: Option<String>,
}

fn trimmed_identifier(identifier: Option<&str>) -> Option<String> {
    identifier.map(str::trim).filter(|identifier| !identifier.is_empty()).map(str::to_owned)
}

pub(crate) async fn chrome_identifier(
    bundle: &Path,
    plists: &dyn IosDeviceKitPlistReading,
) -> TrailResult<Option<String>> {
    let Some(data) = plists.json(&resource(bundle, "profile.plist"), "DeviceKit profile").await? else {
        return Ok(None);
    };
    let profile: DeviceTypeProfile = decode(&data)?;
    Ok(trimmed_identifier(profile.chrome_identifier.as_deref()))
}

/// One `capabilities.displays[]` entry of a CoreSimulator device type. Corner radii are in points
/// of the panel's native (digitizer) orientation.
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct DeviceDisplayProfile {
    #[serde(rename = "screenID")]
    pub screen_id: Option<i64>,
    #[serde(rename = "chromeIdentifier")]
    chrome_identifier: Option<String>,
    #[serde(rename = "cornerRadiusUL")]
    corner_radius_ul: Option<f64>,
    #[serde(rename = "cornerRadiusUR")]
    corner_radius_ur: Option<f64>,
    #[serde(rename = "cornerRadiusLR")]
    corner_radius_lr: Option<f64>,
    #[serde(rename = "cornerRadiusLL")]
    corner_radius_ll: Option<f64>,
}

impl DeviceDisplayProfile {
    pub(crate) fn trimmed_chrome_identifier(&self) -> Option<String> {
        trimmed_identifier(self.chrome_identifier.as_deref())
    }

    pub(crate) fn native_radii(&self) -> Option<DeviceFrameNativeRadii> {
        Some(DeviceFrameNativeRadii {
            upper_left: self.corner_radius_ul?,
            upper_right: self.corner_radius_ur?,
            lower_right: self.corner_radius_lr?,
            lower_left: self.corner_radius_ll?,
        })
    }
}

#[derive(Deserialize)]
struct DeviceTypeCapabilities {
    capabilities: Option<Capabilities>,
}

#[derive(Deserialize)]
struct Capabilities {
    displays: Option<Vec<DeviceDisplayProfile>>,
}

pub(crate) async fn display_profiles(
    bundle: &Path,
    plists: &dyn IosDeviceKitPlistReading,
) -> TrailResult<Vec<DeviceDisplayProfile>> {
    let Some(data) = plists.json(&resource(bundle, "capabilities.plist"), "DeviceKit capabilities").await? else {
        return Ok(Vec::new());
    };
    let document: DeviceTypeCapabilities = decode(&data)?;
    Ok(document.capabilities.and_then(|capabilities| capabilities.displays).unwrap_or_default())
}

#[derive(Debug)]
pub(crate) struct DeviceKitFrameSource {
    pub chrome_identifier: String,
    resources: PathBuf,
    pub strategy: DeviceKitRenderStrategy,
    pub outer_corner_radius_x: f64,
    pub outer_corner_radius_y: f64,
    /// The chrome's pressable buttons and the HID usage DeviceKit declares for each.
    pub hardware_buttons: HashMap<HardwareButton, IosHardwareButtonUsage>,
    /// The chrome's button artwork, drawn around the body of a composite.
    pub buttons: Vec<DeviceKitButton>,
}

impl DeviceKitFrameSource {
    pub(crate) fn pdf_path(&self, name: &str) -> FrameResult<PathBuf> {
        if !is_safe_path_component(name) {
            return Err(IosDeviceFrameResolutionError::UnsafeAssetName);
        }
        Ok(self.resources.join(format!("{name}.pdf")))
    }
}

/// The frame source of one chrome identifier; `None` (logged) when it gives no usable artwork.
pub(crate) async fn resolve_source(
    device_udid: &str,
    chrome_identifier: &str,
    chrome_root: &Path,
    pressable_buttons: bool,
) -> Option<DeviceKitFrameSource> {
    let Some(suffix) = chrome_identifier.strip_prefix(CHROME_IDENTIFIER_PREFIX) else {
        log_unavailable(device_udid, "profile chrome identifier is not a DeviceKit chrome");
        return None;
    };
    if !is_safe_path_component(suffix) {
        log_unavailable(device_udid, "unsafe DeviceKit chrome identifier");
        return None;
    }
    let resources = chrome_root.join(format!("{suffix}.devicechrome")).join("Contents").join("Resources");
    if !resources.starts_with(chrome_root) {
        log_unavailable(device_udid, "DeviceKit resources escaped root");
        return None;
    }
    let path = resources.join("chrome.json");
    let failed = |error: LogValue| {
        LOG.debug(
            "iOS DeviceKit frame source resolution failed",
            &[("udid", LogValue::id(device_udid)), ("error", error)],
        );
    };
    let manifest = on_render_queue(move || {
        let data = std::fs::read(&path)?;
        serde_json::from_slice::<DeviceKitChromeManifest>(&data).map_err(std::io::Error::from)
    })
    .await;
    let manifest = match manifest {
        Some(Ok(manifest)) => manifest,
        Some(Err(error)) => {
            failed(LogValue::error(&error));
            return None;
        }
        None => return None,
    };
    let Some(strategy) = manifest.render_strategy() else {
        log_unavailable(device_udid, "DeviceKit chrome does not provide a composite or complete nine-slice");
        return None;
    };
    let border = manifest.paths.as_ref().and_then(|paths| paths.simple_outside_border.as_ref());
    let buttons = manifest.buttons();
    Some(DeviceKitFrameSource {
        // The profile's value selected the folder and passed the prefix and component checks
        // above. A string of the manifest never reaches `source_revision`.
        chrome_identifier: chrome_identifier.to_owned(),
        resources,
        strategy,
        outer_corner_radius_x: border.and_then(|border| border.corner_radius_x).unwrap_or(0.0),
        outer_corner_radius_y: border.and_then(|border| border.corner_radius_y).unwrap_or(0.0),
        hardware_buttons: if pressable_buttons {
            hardware_button_usages(manifest.inputs.as_deref().unwrap_or_default())
        } else {
            HashMap::new()
        },
        buttons: if pressable_buttons {
            buttons
        } else {
            buttons.into_iter().map(DeviceKitButton::drawn_into_shell).collect()
        },
    })
}
