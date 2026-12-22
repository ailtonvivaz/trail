use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use trail_base::{DeviceId, TrailResult};
use trail_device::DeviceDescriptor;
use trail_ios_frame::{
    IosDeviceFrameRendering, IosDeviceFrameResolver, IosDeviceFrameResolving, IosModelDeviceTypeSource,
};
use trail_runtime::PlatformDeviceFrame;

use crate::locked;

/// One physical device's DeviceKit frame: the device type found by its hardware model and the shared
/// renderer, which keeps its single-flight lookup and rasterization cache.
///
/// The chrome's buttons stay pressable, like the Simulator's: the Desktop presses them through the
/// Session's live hardware button edges, which Indigo carries to the iPhone (side button, volume,
/// Action).
pub struct IosPhysicalDeviceFrame {
    pub resolver: Arc<IosDeviceFrameResolver>,
    source: Arc<IosModelDeviceTypeSource>,
}

impl IosPhysicalDeviceFrame {
    pub fn new(
        device_id: &DeviceId,
        hardware_model: &str,
        directories: Vec<PathBuf>,
        chrome_root: Option<PathBuf>,
        renderer: Option<Arc<dyn IosDeviceFrameRendering>>,
    ) -> Self {
        let source = Arc::new(IosModelDeviceTypeSource::with_directories(hardware_model, directories));
        let mut resolver =
            IosDeviceFrameResolver::new(device_id.native_identifier(), source.clone()).pressable_buttons(true);
        if let Some(chrome_root) = chrome_root {
            resolver = resolver.chrome_root(&chrome_root);
        }
        if let Some(renderer) = renderer {
            resolver = resolver.renderer(renderer);
        }
        Self { resolver: Arc::new(resolver), source }
    }

    /// The upright shell, from the device type's own screen size; no Session needed.
    pub async fn resolve_shell(&self) -> TrailResult<Option<PlatformDeviceFrame>> {
        let Some(geometry) = self.source.portrait_screen_geometry().await? else { return Ok(None) };
        self.resolver.resolve(&geometry).await
    }
}

type Frames = HashMap<DeviceId, (String, Arc<IosPhysicalDeviceFrame>)>;

/// The adapter's frames, one per physical device and hardware model.
pub struct IosDeviceFrameResolvers {
    directories: Vec<PathBuf>,
    chrome_root: Option<PathBuf>,
    renderer: Option<Arc<dyn IosDeviceFrameRendering>>,
    frames: Mutex<Frames>,
}

impl Default for IosDeviceFrameResolvers {
    /// Reads Apple's DeviceKit installation.
    fn default() -> Self {
        Self::new(vec![PathBuf::from(IosModelDeviceTypeSource::DEFAULT_DEVICE_TYPE_DIRECTORY)], None, None)
    }
}

impl IosDeviceFrameResolvers {
    pub fn new(
        directories: Vec<PathBuf>,
        chrome_root: Option<PathBuf>,
        renderer: Option<Arc<dyn IosDeviceFrameRendering>>,
    ) -> Self {
        Self { directories, chrome_root, renderer, frames: Mutex::default() }
    }

    /// `None` when the descriptor has no real hardware model (lockdown could not be read).
    pub fn frame(&self, device: &DeviceDescriptor) -> Option<Arc<IosPhysicalDeviceFrame>> {
        let model = device.hardware_model.as_deref().filter(|model| !model.is_empty() && *model != "unknown")?;
        let mut frames = locked(&self.frames);
        if let Some((existing_model, frame)) = frames.get(&device.device_id)
            && existing_model == model
        {
            return Some(frame.clone());
        }
        let created = Arc::new(IosPhysicalDeviceFrame::new(
            &device.device_id,
            model,
            self.directories.clone(),
            self.chrome_root.clone(),
            self.renderer.clone(),
        ));
        frames.insert(device.device_id.clone(), (model.to_owned(), created.clone()));
        Some(created)
    }
}
