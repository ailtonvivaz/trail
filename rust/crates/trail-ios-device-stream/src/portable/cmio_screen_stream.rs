use std::convert::Infallible;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_ios_device_contracts::{IosDeviceMediaFailure, IosDeviceStream, IosDeviceStreamEventHandler};

use crate::IosDeviceUsbModeTransition;

/// The USB screen capture of iOS 26 or earlier is CoreMediaIO's: only a Mac has it.
pub struct IosDeviceCmioScreenStream(Infallible);

impl IosDeviceCmioScreenStream {
    pub async fn open(
        _udid: &str,
        _device_name: &str,
        _on_usb_mode_transition: IosDeviceUsbModeTransition,
        _events: IosDeviceStreamEventHandler,
    ) -> Result<Arc<Self>, IosDeviceMediaFailure> {
        Err(IosDeviceMediaFailure::Other(
            "The live screen of iOS 26 or earlier is available only on a Mac. Update the device to iOS 27.".into(),
        ))
    }

    pub async fn wait_until_ready(&self, _generation_alive: impl Fn() -> bool + Send + Sync, _: Duration) -> bool {
        match self.0 {}
    }
}

#[async_trait]
impl IosDeviceStream for IosDeviceCmioScreenStream {
    fn request_keyframe(&self) {
        match self.0 {}
    }

    async fn close(&self) -> Result<(), IosDeviceMediaFailure> {
        match self.0 {}
    }
}
