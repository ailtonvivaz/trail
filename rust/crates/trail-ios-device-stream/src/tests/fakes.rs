//! A generation and its stream whose media server is a list in memory, and the hub over them.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Capabilities, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceLockState, DeviceTransport};
use trail_ios_device_contracts::{
    IosDeviceButtonUsage, IosDeviceDigitizerPhase, IosDeviceDisplayInfo, IosDeviceGeneration,
    IosDeviceGenerationFailure, IosDeviceGenerationInfo, IosDeviceInputEdge, IosDeviceInputFailure,
    IosDeviceMediaFailure, IosDeviceMediaMarker, IosDeviceMediaStatus, IosDeviceMediaStream,
    IosDeviceOrientationRequest, IosDeviceOrientationState, IosDevicePanelPoint, IosDevicePixelSize,
    IosDeviceScreenEdge, IosDeviceStream, IosDeviceStreamEvent, IosDeviceStreamEventHandler, IosDeviceTouchPhase,
};
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect};
use trail_stream::{EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamEvent};
use uuid::Uuid;

use crate::hevc_configuration::IosDeviceHevcConfiguration;
use crate::screen_stream_hub::{IosDeviceScreenStreamHub, IosDeviceScreenStreamHubOptions};

pub const UDID: &str = "00008150-001A2B3C4D5E6F70";
pub const SCREEN: IosDevicePixelSize = IosDevicePixelSize { width: 1206, height: 2622 };

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, UDID).unwrap()
}

pub fn screen_geometry() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 402.0, 874.0).unwrap(),
        Some(ScreenPixelSize::new(1206, 2622).unwrap()),
        3.0,
        None,
        None,
        None,
    )
    .unwrap()
}

/// The future a geometry reader answers with.
pub fn reading(
    geometry: impl Future<Output = TrailResult<ScreenGeometry>> + Send + 'static,
) -> Pin<Box<dyn Future<Output = TrailResult<ScreenGeometry>> + Send>> {
    Box::pin(geometry)
}

pub struct FakeMedia {
    pub status: IosDeviceMediaStatus,
    pub status_failure: Option<IosDeviceMediaFailure>,
    pub stop_failure: Option<IosDeviceMediaFailure>,
    pub open_failure: Option<IosDeviceMediaFailure>,
    pub stopped_sessions: Vec<Uuid>,
    pub opened_sessions: Vec<Uuid>,
    pub stream: Option<Arc<FakeStream>>,
    events: Option<IosDeviceStreamEventHandler>,
    /// Delivered while the open is still running (the device streams at once).
    pub events_on_open: Vec<IosDeviceStreamEvent>,
    pub display: IosDeviceDisplayInfo,
}

impl FakeMedia {
    fn strike(&mut self, session: &str) {
        self.status.streams.retain(|stream| stream.client_session_id.as_deref() != Some(session));
        self.status.running = !self.status.streams.is_empty();
        self.status.listed = true;
    }
}

pub struct FakeGeneration {
    info: IosDeviceGenerationInfo,
    media: Arc<Mutex<FakeMedia>>,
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
            media: Arc::new(Mutex::new(FakeMedia {
                status: IosDeviceMediaStatus { running: false, listed: true, streams: Vec::new() },
                status_failure: None,
                stop_failure: None,
                open_failure: None,
                stopped_sessions: Vec::new(),
                opened_sessions: Vec::new(),
                stream: None,
                events: None,
                events_on_open: Vec::new(),
                display: IosDeviceDisplayInfo {
                    width_pixels: Some(1206),
                    height_pixels: Some(2622),
                    scale: Some(3.0),
                    issues: Vec::new(),
                },
            })),
        })
    }

    pub fn media(&self) -> MutexGuard<'_, FakeMedia> {
        lock(&self.media)
    }

    pub fn stream(&self) -> Arc<FakeStream> {
        self.media().stream.clone().expect("a stream was opened")
    }

    pub fn list(&self, running: bool, listed: bool, sessions: &[Option<&str>]) {
        self.media().status = IosDeviceMediaStatus {
            running,
            listed,
            streams: sessions.iter().map(|id| IosDeviceMediaStream::new(*id, None, None)).collect(),
        };
    }

    /// Pushes an event as the library would.
    pub fn emit(&self, event: IosDeviceStreamEvent) {
        let handler = self.media().events.clone();
        if let Some(handler) = handler {
            handler(event);
        }
    }
}

fn not_faked() -> IosDeviceInputFailure {
    IosDeviceInputFailure::Unavailable("The fake generation takes no input.".to_owned())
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
        let media = self.media();
        media.status_failure.clone().map_or_else(|| Ok(media.status.clone()), Err)
    }

    async fn open_stream(
        &self,
        client_session_id: Uuid,
        _timeout: Duration,
        events: IosDeviceStreamEventHandler,
    ) -> Result<Arc<dyn IosDeviceStream>, IosDeviceMediaFailure> {
        let (stream, early) = {
            let mut media = self.media();
            if let Some(failure) = media.open_failure.clone() {
                return Err(failure);
            }
            media.opened_sessions.push(client_session_id);
            media.events = Some(events.clone());
            let stream = Arc::new(FakeStream {
                session_id: client_session_id,
                media: self.media.clone(),
                state: Mutex::default(),
            });
            media.stream = Some(stream.clone());
            media.status.running = true;
            media.status.listed = true;
            media.status.streams.push(IosDeviceMediaStream::new(Some(&client_session_id.to_string()), None, None));
            (stream, media.events_on_open.clone())
        };
        for event in early {
            events(event);
        }
        Ok(stream)
    }

    async fn stop_media_session(&self, client_session_id: Uuid) -> Result<(), IosDeviceMediaFailure> {
        let mut media = self.media();
        if let Some(failure) = media.stop_failure.clone() {
            return Err(failure);
        }
        media.stopped_sessions.push(client_session_id);
        media.strike(&client_session_id.to_string());
        Ok(())
    }

    async fn display_info(&self) -> Result<IosDeviceDisplayInfo, IosDeviceGenerationFailure> {
        Ok(self.media().display.clone())
    }

    async fn capture_screenshot_png(&self) -> Result<Vec<u8>, IosDeviceMediaFailure> {
        Err(IosDeviceMediaFailure::Other("The fake generation takes no screenshot.".to_owned()))
    }

    async fn touch(
        &self,
        _phase: IosDeviceTouchPhase,
        _point: IosDevicePanelPoint,
    ) -> Result<Duration, IosDeviceInputFailure> {
        Err(not_faked())
    }

    async fn digitizer(
        &self,
        _phase: IosDeviceDigitizerPhase,
        _point: IosDevicePanelPoint,
        _edge: IosDeviceScreenEdge,
    ) -> Result<Duration, IosDeviceInputFailure> {
        Err(not_faked())
    }

    async fn button(
        &self,
        _button: IosDeviceButtonUsage,
        _edge: IosDeviceInputEdge,
    ) -> Result<(), IosDeviceInputFailure> {
        Err(not_faked())
    }

    async fn key(&self, _usage: u16, _edge: IosDeviceInputEdge) -> Result<(), IosDeviceInputFailure> {
        Err(not_faked())
    }

    async fn orientation(
        &self,
        _request: IosDeviceOrientationRequest,
    ) -> Result<IosDeviceOrientationState, IosDeviceInputFailure> {
        Err(not_faked())
    }

    async fn close(&self) {}
}

#[derive(Default)]
pub struct FakeStreamState {
    pub close_count: usize,
    pub keyframe_requests: usize,
    pub close_failure: Option<IosDeviceMediaFailure>,
}

pub struct FakeStream {
    pub session_id: Uuid,
    media: Arc<Mutex<FakeMedia>>,
    state: Mutex<FakeStreamState>,
}

impl FakeStream {
    pub fn close_count(&self) -> usize {
        lock(&self.state).close_count
    }

    pub fn keyframe_requests(&self) -> usize {
        lock(&self.state).keyframe_requests
    }

    pub fn fail_close(&self, failure: IosDeviceMediaFailure) {
        lock(&self.state).close_failure = Some(failure);
    }
}

#[async_trait]
impl IosDeviceStream for FakeStream {
    fn request_keyframe(&self) {
        lock(&self.state).keyframe_requests += 1;
    }

    async fn close(&self) -> Result<(), IosDeviceMediaFailure> {
        let failure = {
            let mut state = lock(&self.state);
            state.close_count += 1;
            state.close_failure.clone()
        };
        if let Some(failure) = failure {
            return Err(failure);
        }
        lock(&self.media).strike(&self.session_id.to_string());
        Ok(())
    }
}

pub struct Rig {
    pub generation: Arc<FakeGeneration>,
    pub marker: Arc<IosDeviceMediaMarker>,
    pub hub: Arc<IosDeviceScreenStreamHub>,
    pub clock: Arc<FakeRuntimeClock>,
}

pub fn rig_with(idle_linger: Duration) -> Rig {
    let generation = FakeGeneration::new();
    let marker = Arc::new(IosDeviceMediaMarker::new(None, UDID));
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let options = IosDeviceScreenStreamHubOptions {
        clock: clock.clone(),
        idle_linger,
        // The VPS bytes stand for the hvcC, so changing them changes the configuration.
        configure: Arc::new(|vps: &[u8], _: &[u8], _: &[u8], visible: Option<IosDevicePixelSize>| {
            Ok(IosDeviceHevcConfiguration::with_record(Bytes::copy_from_slice(vps), visible.unwrap_or(SCREEN)))
        }),
        ..Default::default()
    };
    let hub = IosDeviceScreenStreamHub::new(
        generation.clone(),
        device_id(),
        marker.clone(),
        Arc::new(|| reading(async { Ok(screen_geometry()) })),
        options,
    );
    Rig { generation, marker, hub, clock }
}

pub fn rig() -> Rig {
    rig_with(Duration::ZERO)
}

pub fn sized_parameter_sets(vps: u8, size: IosDevicePixelSize) -> IosDeviceStreamEvent {
    IosDeviceStreamEvent::ParameterSets { vps: vec![vps], sps: vec![2], pps: vec![3], visible_pixels: Some(size) }
}

pub fn parameter_sets(vps: u8) -> IosDeviceStreamEvent {
    sized_parameter_sets(vps, SCREEN)
}

pub fn unit_payload(byte: u8) -> Bytes {
    Bytes::from(vec![0, 0, 0, 1, byte])
}

pub fn access_unit(byte: u8, is_sync: bool) -> IosDeviceStreamEvent {
    IosDeviceStreamEvent::AccessUnit { data: unit_payload(byte), is_sync, rtp_timestamp: u32::from(byte) }
}

pub async fn next_chunk(subscription: &Arc<dyn PlatformScreenStreamSubscription>) -> EncodedScreenChunk {
    let chunk = async {
        loop {
            match subscription.next().await {
                Ok(Some(ScreenStreamEvent::Chunk(chunk))) => return Ok(chunk),
                Ok(Some(_)) => {}
                Ok(None) => return Err(TrailError::new(TrailErrorCode::Cancelled, "the stream ended")),
                Err(terminal) => return Err(terminal.error),
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(30), chunk).await.expect("a chunk arrives").expect("a chunk")
}

pub async fn wait_until(condition: impl Fn() -> bool) {
    for _ in 0..500 {
        if condition() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

pub fn reason(error: &TrailError) -> Option<&str> {
    error.details.iter().find(|detail| detail.key == "reason").map(|detail| detail.value.as_str())
}
