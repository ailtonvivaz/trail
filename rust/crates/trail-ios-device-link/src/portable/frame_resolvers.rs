use std::convert::Infallible;
use std::sync::Arc;

use trail_base::TrailResult;
use trail_device::DeviceDescriptor;
use trail_ios_frame::IosDeviceFrameResolving;
use trail_runtime::PlatformDeviceFrame;

/// The shell of one physical device. There is none here: the artwork comes with Xcode.
pub struct IosPhysicalDeviceFrame {
    pub resolver: Arc<dyn IosDeviceFrameResolving>,
    none: Infallible,
}

impl IosPhysicalDeviceFrame {
    pub async fn resolve_shell(&self) -> TrailResult<Option<PlatformDeviceFrame>> {
        match self.none {}
    }
}

/// The shells of the physical devices: no device has one off the Mac.
#[derive(Debug, Clone, Copy, Default)]
pub struct IosDeviceFrameResolvers {
    _none: (),
}

impl IosDeviceFrameResolvers {
    pub fn frame(&self, _device: &DeviceDescriptor) -> Option<Arc<IosPhysicalDeviceFrame>> {
        None
    }
}
