//! The foldable iPhone simulator's 3D model, read in place from the Mac's active Xcode.

use std::path::Path;
use std::process::Stdio;

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace};
use trail_daemon_services::{
    DaemonDeviceModelFile, DaemonDeviceModelFormat, DaemonDeviceModelKind, DaemonDeviceModelSource,
};
use trail_device::DeviceFoldState;
use trail_ios_toolchain::read_property_list;
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "device-model");

const MODEL: &str = "SharedFrameworks/DeviceKit.framework/Versions/A/PlugIns/\
                     CoreDevicePopDeviceKitExtension.devicekitplugin/Contents/Resources/V68.usdz";

/// The model is Apple's and never leaves Xcode but through the daemon: clients, the desktop
/// included, get it from here (apps only draw).
pub(super) struct XcodeDeviceModelSource;

#[async_trait]
impl DaemonDeviceModelSource for XcodeDeviceModelSource {
    async fn model_file(
        &self,
        device_id: &DeviceId,
        _hardware_model: Option<&str>,
        fold: &DeviceFoldState,
    ) -> Option<DaemonDeviceModelFile> {
        // Only the iOS Simulator's multi-panel device is modelled by this file.
        if device_id.namespace() != DeviceNamespace::IosSimulator || fold.panel_count != 2 {
            LOG.debug(
                "No Xcode model for this foldable",
                &[("deviceId", LogValue::id(device_id)), ("panelCount", LogValue::public(fold.panel_count))],
            );
            return None;
        }
        let developer_directory = developer_directory().await?;
        // `<Xcode>/Contents/Developer` -> `<Xcode>/Contents/SharedFrameworks/...`
        let contents = Path::new(&developer_directory).parent()?;
        let path = contents.join(MODEL);
        if let Err(error) = std::fs::File::open(&path) {
            LOG.debug(
                "Fold model not found in active Xcode",
                &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
            );
            return None;
        }
        Some(DaemonDeviceModelFile {
            kind: DaemonDeviceModelKind::Foldable3d,
            format: DaemonDeviceModelFormat::Usdz,
            source_description: format!("xcode-{}:{MODEL}", xcode_build(contents)),
            // The finishes the file carries; the client picks one by its own appearance.
            variants: vec!["Dark".to_owned(), "Light".to_owned()],
            path,
        })
    }
}

async fn developer_directory() -> Option<String> {
    if let Some(named) = std::env::var("DEVELOPER_DIR").ok().filter(|directory| !directory.is_empty()) {
        return Some(named);
    }
    let answer = tokio::process::Command::new("/usr/bin/xcode-select")
        .arg("-p")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .output()
        .await;
    match answer {
        Ok(output) if output.status.success() => {
            let directory = String::from_utf8_lossy(&output.stdout).trim().to_owned();
            (!directory.is_empty()).then_some(directory)
        }
        Ok(output) => {
            LOG.debug("xcode-select failed", &[("status", LogValue::private(output.status))]);
            None
        }
        Err(error) => {
            LOG.debug("xcode-select unavailable", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

/// `ProductBuildVersion` of the Xcode the model came from; `unknown` when it cannot be read.
fn xcode_build(contents: &Path) -> String {
    let build = read_property_list(&contents.join("version.plist"))
        .and_then(|version| version.get("ProductBuildVersion")?.as_string().map(str::to_owned))
        .filter(|build| !build.is_empty() && build.len() <= 32 && build.chars().all(char::is_alphanumeric));
    build.unwrap_or_else(|| {
        LOG.debug("Xcode version.plist has no usable ProductBuildVersion", &[]);
        "unknown".to_owned()
    })
}

/// Every model this host can serve: the first source that has one for the device.
pub(super) struct HostDeviceModelSource(pub(super) Vec<Box<dyn DaemonDeviceModelSource>>);

#[async_trait]
impl DaemonDeviceModelSource for HostDeviceModelSource {
    async fn model_file(
        &self,
        device_id: &DeviceId,
        hardware_model: Option<&str>,
        fold: &DeviceFoldState,
    ) -> Option<DaemonDeviceModelFile> {
        for source in &self.0 {
            if let Some(file) = source.model_file(device_id, hardware_model, fold).await {
                return Some(file);
            }
        }
        None
    }
}
