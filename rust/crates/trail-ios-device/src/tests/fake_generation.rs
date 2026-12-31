use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest};
use trail_device::{DeviceLockState, DeviceTransport};
use trail_ios_device_accessibility::testing::{FakeDeviceServices, FakeRemoteAxService};
use trail_ios_device_contracts::{
    IosDeviceButtonUsage, IosDeviceDigitizerPhase, IosDeviceDisplayInfo, IosDeviceGeneration,
    IosDeviceGenerationFailure, IosDeviceGenerationInfo, IosDeviceInputEdge, IosDeviceInputFailure,
    IosDeviceMediaFailure, IosDeviceMediaStatus, IosDeviceOrientationRequest, IosDeviceOrientationState,
    IosDevicePanelPoint, IosDeviceRemoteAxOpening, IosDeviceScreenEdge, IosDeviceServices, IosDeviceStream,
    IosDeviceStreamEventHandler, IosDeviceTouchPhase,
};
use trail_runtime::DevicePhysicalOrientation;
use uuid::Uuid;

type OnKey = Box<dyn Fn(u16) + Send + Sync>;
type OnTouch = Box<dyn Fn(IosDeviceTouchPhase, IosDevicePanelPoint) -> Duration + Send + Sync>;

/// An unlocked iPhone held upright; it streams nothing and counts the fingers put on it.
pub(super) struct FakeGeneration {
    info: IosDeviceGenerationInfo,
    tools: Option<(Arc<FakeDeviceServices>, Arc<FakeRemoteAxService>)>,
    pub touches: Arc<AtomicUsize>,
    /// Where the finger was at each report, from the last time it went down.
    pub path: Mutex<Vec<IosDevicePanelPoint>>,
    pub on_touch: Mutex<Option<OnTouch>>,
    /// What a key does, by its usage; without it the phone takes no key.
    pub on_key: Mutex<Option<OnKey>>,
}

impl FakeGeneration {
    #[cfg(target_os = "macos")]
    pub fn new() -> Arc<Self> {
        Self::with_tools(None)
    }

    pub fn with_tools(tools: Option<(Arc<FakeDeviceServices>, Arc<FakeRemoteAxService>)>) -> Arc<Self> {
        Arc::new(Self {
            tools,
            touches: Arc::default(),
            path: Mutex::default(),
            on_touch: Mutex::default(),
            on_key: Mutex::default(),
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

impl Capabilities for FakeGeneration {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        if let Some((services, remote_ax)) = &self.tools {
            request
                .offer::<dyn IosDeviceServices>(|| services.clone())
                .offer::<dyn IosDeviceRemoteAxOpening>(|| remote_ax.clone());
        }
    }
}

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
        phase: IosDeviceTouchPhase,
        point: IosDevicePanelPoint,
    ) -> Result<Duration, IosDeviceInputFailure> {
        let elapsed = self.on_touch.lock().unwrap().as_ref().map_or(Duration::ZERO, |receive| receive(phase, point));
        let mut path = self.path.lock().unwrap();
        if phase == IosDeviceTouchPhase::Down {
            self.touches.fetch_add(1, Ordering::SeqCst);
            path.clear();
        }
        path.push(point);
        Ok(elapsed)
    }

    async fn digitizer(
        &self,
        _phase: IosDeviceDigitizerPhase,
        _point: IosDevicePanelPoint,
        _edge: IosDeviceScreenEdge,
    ) -> Result<Duration, IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn button(
        &self,
        _button: IosDeviceButtonUsage,
        _edge: IosDeviceInputEdge,
    ) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn key(&self, usage: u16, edge: IosDeviceInputEdge) -> Result<(), IosDeviceInputFailure> {
        let on_key = self.on_key.lock().unwrap();
        let on_key = on_key.as_ref().ok_or_else(unused_input)?;
        if edge == IosDeviceInputEdge::Down {
            on_key(usage);
        }
        Ok(())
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
