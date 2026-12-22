//! The Simulator's device type and plists, read through the host's commands.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use async_trait::async_trait;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{LOG, SharedCommandExecutor, SimulatorCommand};
use trail_logging::LogValue;

use crate::chrome_source::standardized;
use crate::device_type::{IosDeviceKitPlistReading, IosDeviceTypeBundle, IosDeviceTypeSource};

const COMMAND_TIMEOUT: Duration = Duration::from_secs(10);
const LIST_OUTPUT_LIMIT_BYTES: usize = 32 * 1_024 * 1_024;
const PLIST_OUTPUT_LIMIT_BYTES: usize = 1_024 * 1_024;

async fn command_json(
    executor: &SharedCommandExecutor,
    command: SimulatorCommand,
    label: &'static str,
) -> TrailResult<Option<Vec<u8>>> {
    let result = executor.run(command, COMMAND_TIMEOUT).await?;
    if !result.termination.succeeded() {
        LOG.debug(
            "iOS DeviceKit command exited unsuccessfully",
            &[("label", LogValue::private(label)), ("stderr", LogValue::private(&result.standard_error))],
        );
        return Ok(None);
    }
    if result.standard_output.is_empty() {
        LOG.debug("iOS DeviceKit command returned an empty JSON document", &[("label", LogValue::private(label))]);
        return Ok(None);
    }
    Ok(Some(result.standard_output.into_bytes()))
}

fn decode<T: DeserializeOwned>(data: &[u8]) -> TrailResult<T> {
    serde_json::from_slice(data).map_err(|error| {
        LOG.debug("iOS DeviceKit command output could not be decoded", &[("error", LogValue::error(&error))]);
        TrailError::new(TrailErrorCode::Internal, "The simctl output could not be decoded.")
    })
}

#[derive(Deserialize)]
struct DevicesDocument {
    devices: HashMap<String, Vec<Device>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Device {
    udid: String,
    device_type_identifier: Option<String>,
}

#[derive(Deserialize)]
struct DeviceTypesDocument {
    devicetypes: Vec<DeviceType>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeviceType {
    identifier: String,
    bundle_path: Option<String>,
    product_family: Option<String>,
}

/// Found through `simctl`: the device's `deviceTypeIdentifier`, then the `.simdevicetype` bundle
/// path CoreSimulator reports for that identifier.
pub struct IosSimulatorDeviceTypeSource {
    device_udid: String,
    xcrun_path: String,
    executor: SharedCommandExecutor,
}

impl IosSimulatorDeviceTypeSource {
    pub fn new(device_udid: impl Into<String>, xcrun_path: impl Into<String>, executor: SharedCommandExecutor) -> Self {
        Self { device_udid: device_udid.into(), xcrun_path: xcrun_path.into(), executor }
    }

    async fn list<T: DeserializeOwned>(&self, what: &str, label: &'static str) -> TrailResult<Option<T>> {
        let command = SimulatorCommand::new(self.xcrun_path.clone(), ["simctl", "list", "-j", what])
            .output_limit_bytes(LIST_OUTPUT_LIMIT_BYTES);
        command_json(&self.executor, command, label).await?.map(|data| decode(&data)).transpose()
    }

    fn log_unavailable(&self, reason: &'static str) {
        LOG.debug(
            "iOS DeviceKit frame unavailable",
            &[("udid", LogValue::id(&self.device_udid)), ("reason", LogValue::private(reason))],
        );
    }
}

#[async_trait]
impl IosDeviceTypeSource for IosSimulatorDeviceTypeSource {
    async fn device_type(&self) -> TrailResult<Option<IosDeviceTypeBundle>> {
        let Some(devices) = self.list::<DevicesDocument>("devices", "simctl devices").await? else {
            return Ok(None);
        };
        let identifier = devices
            .devices
            .into_values()
            .flatten()
            .find(|device| device.udid.eq_ignore_ascii_case(&self.device_udid))
            .and_then(|device| device.device_type_identifier)
            .filter(|identifier| !identifier.is_empty());
        let Some(identifier) = identifier else {
            self.log_unavailable("simctl device type is unavailable");
            return Ok(None);
        };
        let Some(types) = self.list::<DeviceTypesDocument>("devicetypes", "simctl devicetypes").await? else {
            return Ok(None);
        };
        let found = types.devicetypes.into_iter().find(|kind| kind.identifier == identifier);
        let product_family = found.as_ref().and_then(|kind| kind.product_family.clone());
        let Some(bundle_path) = found.and_then(|kind| kind.bundle_path).filter(|path| path.starts_with('/')) else {
            self.log_unavailable("simctl device type bundle is unavailable");
            return Ok(None);
        };
        Ok(Some(IosDeviceTypeBundle { bundle_path: standardized(&PathBuf::from(bundle_path)), product_family }))
    }
}

/// Reads a DeviceKit plist through `plutil`.
pub struct IosSimulatorPlistReader {
    executor: SharedCommandExecutor,
}

impl IosSimulatorPlistReader {
    pub fn new(executor: SharedCommandExecutor) -> Self {
        Self { executor }
    }
}

#[async_trait]
impl IosDeviceKitPlistReading for IosSimulatorPlistReader {
    async fn json(&self, path: &Path, label: &'static str) -> TrailResult<Option<Vec<u8>>> {
        let arguments =
            ["-convert", "json", "-o", "-"].map(str::to_owned).into_iter().chain([path.display().to_string()]);
        let command = SimulatorCommand::new("/usr/bin/plutil", arguments).output_limit_bytes(PLIST_OUTPUT_LIMIT_BYTES);
        command_json(&self.executor, command, label).await
    }
}
