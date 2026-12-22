//! The 3D models this daemon has for foldable devices.

use std::path::PathBuf;

use async_trait::async_trait;
use trail_android_emulator::AndroidFoldArtSources;
use trail_base::{DeviceId, DeviceNamespace};
use trail_daemon_services::{
    DaemonDeviceModelFile, DaemonDeviceModelFormat, DaemonDeviceModelKind, DaemonDeviceModelSource,
};
use trail_device::DeviceFoldState;
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "device-model");

/// An Android Emulator fold's model is built by the client from its AVD skin art: the daemon packs
/// that art into `cache_directory` and serves the package, so every client draws it the same way.
/// The foldable iPhone's model is the iOS provider's to serve.
pub struct AndroidFoldModelSource {
    pub sources: AndroidFoldArtSources,
    pub cache_directory: PathBuf,
}

#[async_trait]
impl DaemonDeviceModelSource for AndroidFoldModelSource {
    async fn model_file(
        &self,
        device_id: &DeviceId,
        hardware_model: Option<&str>,
        fold: &DeviceFoldState,
    ) -> Option<DaemonDeviceModelFile> {
        let hardware_model =
            hardware_model.filter(|_| device_id.namespace() == DeviceNamespace::AndroidEmulator).map(str::to_owned);
        let sources = self.sources.clone();
        let cache_directory = self.cache_directory.clone();
        let packed = match hardware_model {
            None => None,
            Some(model) => tokio::task::spawn_blocking(move || sources.pack(&model, &cache_directory))
                .await
                .unwrap_or_else(|error| {
                    LOG.debug("Packing the Android fold art stopped", &[("cause", LogValue::error(&error))]);
                    None
                }),
        };
        let Some(packed) = packed else {
            LOG.debug(
                "No Android fold model for this device",
                &[("deviceId", LogValue::id(device_id)), ("panelCount", LogValue::public(fold.panel_count))],
            );
            return None;
        };
        Some(DaemonDeviceModelFile {
            path: packed.path,
            kind: DaemonDeviceModelKind::Foldable3d,
            format: DaemonDeviceModelFormat::AndroidFoldArt,
            source_description: format!("android-skin:{}", packed.skin_name),
            variants: vec!["Dark".to_owned(), "Light".to_owned()],
        })
    }
}
