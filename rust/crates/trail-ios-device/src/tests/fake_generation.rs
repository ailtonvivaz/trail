use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::Capabilities;
use trail_device::{DeviceLockState, DeviceTransport};
use trail_ios_device_contracts::{
    IosDeviceButtonUsage, IosDeviceDigitizerPhase, IosDeviceDisplayInfo, IosDeviceGeneration,
    IosDeviceGenerationFailure, IosDeviceGenerationInfo, IosDeviceInputEdge, IosDeviceInputFailure,
    IosDeviceMediaFailure, IosDeviceMediaStatus, IosDeviceOrientationRequest, IosDeviceOrientationState,
    IosDevicePanelPoint, IosDeviceScreenEdge, IosDeviceStream, IosDeviceStreamEventHandler, IosDeviceTouchPhase,
};
use trail_runtime::DevicePhysicalOrientation;
use uuid::Uuid;

/// An unlocked iPhone held upright; it streams nothing and takes no input.
pub(super) struct FakeGeneration {
    info: IosDeviceGenerationInfo,
}

impl FakeGeneration {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            info: IosDeviceGenerationInfo {
                transport: DeviceTransport::Usb,
                rsd_port: 58783,
                services: Vec::new(),
                lock_state: Some(DeviceLockState::Unlocked),
            },
        })
    }
}

fn unused_media() -> IosDeviceMediaFailure {
    IosDeviceMediaFailure::Other("not used by these tests".into())
}

fn unused_input() -> IosDeviceInputFailure {
    IosDeviceInputFailure::Unavailable("not used by these tests".into())
}

impl Capabilities for FakeGeneration {}

#[async_trait]
impl IosDeviceGeneration for FakeGeneration {
    fn info(&self) -> &IosDeviceGenerationInfo {
        &self.info
    }

    async fn ping(&self) -> Result<(), IosDeviceGenerationFailure> {
        Ok(())
    }

    fn lock_state(&self) -> Option<DeviceLockState> {
        self.info.lock_state
    }

    fn is_alive(&self) -> bool {
        true
    }

    async fn media_status(&self) -> Result<IosDeviceMediaStatus, IosDeviceMediaFailure> {
        Err(unused_media())
    }

    async fn open_stream(
        &self,
        _client_session_id: Uuid,
        _timeout: Duration,
        _events: IosDeviceStreamEventHandler,
    ) -> Result<Arc<dyn IosDeviceStream>, IosDeviceMediaFailure> {
        Err(unused_media())
    }

    async fn stop_media_session(&self, _client_session_id: Uuid) -> Result<(), IosDeviceMediaFailure> {
        Ok(())
    }

    async fn display_info(&self) -> Result<IosDeviceDisplayInfo, IosDeviceGenerationFailure> {
        Ok(IosDeviceDisplayInfo {
            width_pixels: Some(1206),
            height_pixels: Some(2622),
            scale: Some(3.0),
            issues: Vec::new(),
        })
    }

    async fn capture_screenshot_png(&self) -> Result<Vec<u8>, IosDeviceMediaFailure> {
        Err(unused_media())
    }

    async fn touch(
        &self,
        _phase: IosDeviceTouchPhase,
        _point: IosDevicePanelPoint,
    ) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn digitizer(
        &self,
        _phase: IosDeviceDigitizerPhase,
        _point: IosDevicePanelPoint,
        _edge: IosDeviceScreenEdge,
    ) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn button(
        &self,
        _button: IosDeviceButtonUsage,
        _edge: IosDeviceInputEdge,
    ) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn key(&self, _usage: u16, _edge: IosDeviceInputEdge) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn orientation(
        &self,
        _request: IosDeviceOrientationRequest,
    ) -> Result<IosDeviceOrientationState, IosDeviceInputFailure> {
        Ok(IosDeviceOrientationState {
            orientation: DevicePhysicalOrientation::Portrait,
            non_flat_orientation: DevicePhysicalOrientation::Portrait,
            locked: false,
        })
    }

    async fn close(&self) {}
}
