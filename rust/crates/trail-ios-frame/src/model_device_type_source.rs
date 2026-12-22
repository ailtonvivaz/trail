//! The device type of a physical iPhone or iPad, found by its hardware model.

use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::LOG;
use crate::device_type::{IosDeviceTypeBundle, IosDeviceTypeSource, resource};

#[derive(Default)]
struct State {
    found: Option<IosDeviceTypeBundle>,
    logged_missing: bool,
}

/// The `.simdevicetype` bundle whose `profile.plist` `modelIdentifier` equals the device's
/// lockdown `ProductType` (case-sensitive, exact). CoreSimulator ships one bundle per model, each
/// naming its DeviceKit chrome, so no model table lives in Trail; a model Xcode has no bundle for
/// gets no frame.
///
/// A found bundle is kept; "no bundle" is not (a newer Xcode can add it), but is logged once per
/// model so repeated frame requests do not repeat the line.
pub struct IosModelDeviceTypeSource {
    model_identifier: String,
    directories: Vec<PathBuf>,
    state: Mutex<State>,
}

impl IosModelDeviceTypeSource {
    /// Where CoreSimulator installs its device type bundles.
    pub const DEFAULT_DEVICE_TYPE_DIRECTORY: &'static str = "/Library/Developer/CoreSimulator/Profiles/DeviceTypes";

    pub fn new(model_identifier: impl Into<String>) -> Self {
        Self::with_directories(model_identifier, vec![PathBuf::from(Self::DEFAULT_DEVICE_TYPE_DIRECTORY)])
    }

    pub fn with_directories(model_identifier: impl Into<String>, directories: Vec<PathBuf>) -> Self {
        Self { model_identifier: model_identifier.into(), directories, state: Mutex::default() }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        // Every critical section leaves the state whole.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The device's screen held upright, from the first integrated display of the bundle's
    /// `capabilities.plist` (native pixels and scale). Lets a shell be drawn before any Session
    /// reads the live geometry. `None` when there is no bundle or the plist names no integrated
    /// display.
    pub async fn portrait_screen_geometry(&self) -> TrailResult<Option<ScreenGeometry>> {
        let Some(bundle) = self.device_type().await? else { return Ok(None) };
        let root = match plist::Value::from_file(resource(&bundle.bundle_path, "capabilities.plist")) {
            Ok(root) => root,
            Err(error) => {
                LOG.debug(
                    "iOS DeviceKit capabilities could not be read for the shell geometry",
                    &[("error", LogValue::error(&error))],
                );
                return Ok(None);
            }
        };
        let Some((width, height, scale)) = integrated_display(&root) else {
            let name = bundle.bundle_path.file_name().unwrap_or_default().to_string_lossy();
            LOG.debug("iOS DeviceKit capabilities name no integrated display", &[("bundle", LogValue::private(name))]);
            return Ok(None);
        };
        let geometry = || {
            ScreenGeometry::new(
                ScreenRect::new(0.0, 0.0, width as f64 / scale, height as f64 / scale)?,
                Some(ScreenPixelSize::new(width, height)?),
                scale,
                None,
                None,
                None,
            )
        };
        Ok(match geometry() {
            Ok(geometry) => Some(geometry),
            Err(error) => {
                LOG.debug(
                    "iOS DeviceKit capabilities could not be read for the shell geometry",
                    &[("error", LogValue::error(&error))],
                );
                None
            }
        })
    }
}

/// Width, height and scale of the first display of type `integrated`.
fn integrated_display(root: &plist::Value) -> Option<(i64, i64, f64)> {
    let displays = root
        .as_dictionary()?
        .get("capabilities")?
        .as_dictionary()?
        .get("displays")?
        .as_array()?
        .iter()
        .map(plist::Value::as_dictionary)
        .collect::<Option<Vec<_>>>()?;
    let display = displays
        .into_iter()
        .find(|display| display.get("displayType").and_then(plist::Value::as_string) == Some("integrated"))?;
    let number = |key: &str| {
        let value = display.get(key)?;
        value.as_signed_integer().map(|value| value as f64).or_else(|| value.as_real())
    };
    let (width, height, scale) = (number("width")? as i64, number("height")? as i64, number("scale")?);
    (width > 0 && height > 0 && scale > 0.0 && scale.is_finite()).then_some((width, height, scale))
}

#[async_trait]
impl IosDeviceTypeSource for IosModelDeviceTypeSource {
    async fn device_type(&self) -> TrailResult<Option<IosDeviceTypeBundle>> {
        if let Some(found) = self.state().found.clone() {
            return Ok(Some(found));
        }
        let model = self.model_identifier.clone();
        let directories = self.directories.clone();
        let found = tokio::task::spawn_blocking(move || scan(&directories, &model)).await.map_err(|error| {
            LOG.debug("iOS DeviceKit device type scan ended early", &[("error", LogValue::error(&error))]);
            TrailError::new(TrailErrorCode::Internal, "The device type scan ended early.")
        })?;
        let log_missing = {
            let mut state = self.state();
            match &found {
                Some(found) => {
                    state.found = Some(found.clone());
                    false
                }
                None => !std::mem::replace(&mut state.logged_missing, true),
            }
        };
        if log_missing {
            LOG.debug(
                "iOS DeviceKit frame unavailable for the physical model; no device type bundle has its modelIdentifier",
                &[("modelIdentifier", LogValue::private(&self.model_identifier))],
            );
        }
        Ok(found)
    }
}

/// The `.simdevicetype` bundles of `directory`, in name order.
fn device_type_bundles(directory: &Path) -> std::io::Result<Vec<PathBuf>> {
    let mut bundles = Vec::new();
    for entry in std::fs::read_dir(directory)? {
        let path = entry?.path();
        if path.extension().is_some_and(|extension| extension == "simdevicetype") {
            bundles.push(path);
        }
    }
    bundles.sort();
    Ok(bundles)
}

fn scan(directories: &[PathBuf], model_identifier: &str) -> Option<IosDeviceTypeBundle> {
    let sibling = chassis_sibling(model_identifier);
    let mut fallback = None;
    let found = |bundle_path: PathBuf| IosDeviceTypeBundle { bundle_path, product_family: None };
    for directory in directories {
        let bundles = match device_type_bundles(directory) {
            Ok(bundles) => bundles,
            Err(error) => {
                LOG.debug(
                    "iOS DeviceKit device type directory could not be listed",
                    &[("error", LogValue::error(&error))],
                );
                continue;
            }
        };
        for bundle in bundles {
            let profile = match plist::Value::from_file(resource(&bundle, "profile.plist")) {
                Ok(profile) => profile,
                Err(error) => {
                    let name = bundle.file_name().unwrap_or_default().to_string_lossy();
                    LOG.debug(
                        "iOS DeviceKit device type profile skipped",
                        &[("bundle", LogValue::private(name)), ("error", LogValue::error(&error))],
                    );
                    continue;
                }
            };
            let Some(model) = profile
                .as_dictionary()
                .and_then(|profile| profile.get("modelIdentifier"))
                .and_then(plist::Value::as_string)
            else {
                continue;
            };
            if model == model_identifier {
                return Some(found(bundle));
            }
            if fallback.is_none() && sibling == Some(model) {
                fallback = Some(found(bundle));
            }
        }
    }
    fallback
}

/// CoreSimulator ships one `.simdevicetype` per iPad/iPhone generation (typically the Wi-Fi
/// variant), while physical devices report separate identifiers for Cellular or high-storage SKUs
/// sharing the identical chassis.
fn chassis_sibling(model_identifier: &str) -> Option<&'static str> {
    Some(match model_identifier {
        // iPad Pro 11-inch (1st–4th gen, M4, M5)
        "iPad8,2" | "iPad8,3" | "iPad8,4" => "iPad8,1",
        "iPad8,10" => "iPad8,9",
        "iPad13,4" | "iPad13,6" | "iPad13,7" => "iPad13,5",
        "iPad14,4" => "iPad14,3",
        "iPad16,3" => "iPad16,4",
        "iPad17,1" => "iPad17,2",
        // iPad Pro 12.9-inch / 13-inch
        "iPad8,6" | "iPad8,7" | "iPad8,8" => "iPad8,5",
        "iPad8,11" => "iPad8,12",
        "iPad13,8" | "iPad13,9" | "iPad13,11" => "iPad13,10",
        "iPad14,6" => "iPad14,5",
        "iPad16,5" => "iPad16,6",
        "iPad17,3" => "iPad17,4",
        // iPad Air
        "iPad11,4" => "iPad11,3",
        "iPad13,1" => "iPad13,2",
        "iPad13,16" => "iPad13,17",
        "iPad14,8" => "iPad14,9",
        "iPad14,10" => "iPad14,11",
        "iPad15,4" => "iPad15,3",
        "iPad15,6" => "iPad15,5",
        "iPad16,8" => "iPad16,9",
        "iPad16,10" => "iPad16,11",
        // iPad & iPad mini
        "iPad11,2" => "iPad11,1",
        "iPad11,6" => "iPad11,7",
        "iPad12,1" => "iPad12,2",
        "iPad13,19" => "iPad13,18",
        "iPad14,2" => "iPad14,1",
        "iPad15,8" => "iPad15,7",
        "iPad16,1" => "iPad16,2",
        _ => return None,
    })
}
