//! A daemon application over a fake device whose screen can be streamed and touched.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::Notify;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_daemon_services::ScreenStreamController;
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, PhysicalDeviceConnection,
};
use trail_runtime::{
    InteractivePointerContact, InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint, PlatformActionResult,
    PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch, SessionClientKind,
    SessionOwnerRequest, SessionSnapshot,
};
use trail_session::testing::{
    FakeIdGenerator, FakeInputFixture, FakeOutputFixture, FakeScreenVideoDevice, FakeSessionAdapter,
};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent,
    ScreenStreamFormat, ScreenStreamTerminal,
};

/// Delivers its events, then waits until it is cancelled.
#[derive(Default)]
pub struct Subscription {
    events: Mutex<VecDeque<ScreenStreamEvent>>,
    cancelled: Notify,
    cancel_count: AtomicUsize,
    keyframe_requests: AtomicUsize,
}

impl Subscription {
    pub fn delivering(events: impl IntoIterator<Item = ScreenStreamEvent>) -> Arc<Self> {
        Arc::new(Self { events: Mutex::new(events.into_iter().collect()), ..Self::default() })
    }

    pub fn cancel_count(&self) -> usize {
        self.cancel_count.load(Ordering::SeqCst)
    }

    pub fn keyframe_requests(&self) -> usize {
        self.keyframe_requests.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for Subscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        let cancelled = self.cancelled.notified();
        if self.cancel_count() > 0 {
            return Ok(None);
        }
        let event = self.events.lock().unwrap_or_else(PoisonError::into_inner).pop_front();
        if event.is_some() {
            return Ok(event);
        }
        cancelled.await;
        Ok(None)
    }

    fn request_keyframe(&self) {
        self.keyframe_requests.fetch_add(1, Ordering::SeqCst);
    }

    fn cancel(&self) {
        self.cancel_count.fetch_add(1, Ordering::SeqCst);
        self.cancelled.notify_waiters();
    }
}

fn geometry() -> ScreenGeometry {
    let points = ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap();
    ScreenGeometry::new(points, Some(ScreenPixelSize::new(200, 400).unwrap()), 2.0, None, None, None).unwrap()
}

pub fn chunk(sequence: u64) -> EncodedScreenChunk {
    EncodedScreenChunk::new(
        ScreenStreamChunkKind::Keyframe,
        ScreenStreamCodec::H264,
        ScreenStreamFormat::Avcc,
        ScreenStreamEpoch::new(1).unwrap(),
        sequence,
        1,
        geometry(),
        vec![1, 2, 3].into(),
    )
    .unwrap()
}

fn png_header() -> Vec<u8> {
    let mut bytes = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13];
    bytes.extend(*b"IHDR");
    bytes.extend(200_u32.to_be_bytes());
    bytes.extend(400_u32.to_be_bytes());
    bytes
}

/// How long the daemon waits before it opens a physical iPhone's screen again.
const PAUSE_NANOSECONDS: u64 = 250_000_000;

pub struct Fixture {
    pub device_id: DeviceId,
    pub adapter: Arc<FakeSessionAdapter>,
    pub application: Arc<DaemonApplication>,
    /// The daemon's own clock, which only the test moves.
    pub clock: Arc<FakeRuntimeClock>,
    pub subscription: Arc<Subscription>,
    pub video: Arc<FakeScreenVideoDevice>,
    /// Every frame the device's screen was touched with.
    pub touches: Arc<Mutex<Vec<InteractivePointerEvent>>>,
    _directory: tempfile::TempDir,
}

impl Fixture {
    pub fn new() -> Self {
        Self::on(DeviceNamespace::IosSimulator, Subscription::delivering([]))
    }

    pub fn on(namespace: DeviceNamespace, subscription: Arc<Subscription>) -> Self {
        let device_id = DeviceId::new(namespace, "stream").unwrap();
        let mut device =
            DeviceDescriptorInit::new(device_id.clone(), "Stream Device", "Test OS", DeviceObservedState::Started, 1);
        device.boot_identity = Some("stream-boot".to_owned());
        if namespace == DeviceNamespace::IosDevice {
            let usb = DeviceTransport::Usb;
            device.physical_connection =
                Some(PhysicalDeviceConnection::new([usb], usb, "Example Phone", None, None).unwrap());
        }
        let screenshot = PlatformScreenshot::new(png_header(), geometry(), "a".repeat(64)).unwrap();
        let mut output = FakeOutputFixture::new(geometry(), screenshot, HashMap::new());
        output.screen_stream_subscription = Some(subscription.clone());
        let video = Arc::new(FakeScreenVideoDevice::new(false));
        output.screen_video = Some(video.clone());
        let touches = Arc::new(Mutex::new(Vec::new()));
        let touched = touches.clone();
        let input = FakeInputFixture::with_result(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 1,
            dispatch_nanoseconds: 1,
            touches: Vec::new(),
        })
        .with_interactive_pointer(move |event| {
            touched.lock().unwrap_or_else(PoisonError::into_inner).push(event.clone());
            Ok(())
        });
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake",
            namespace,
            vec![DeviceDescriptor::new(device).unwrap()],
            Some(output),
            Some(input),
            None,
        ));
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-streams", vec![adapter.clone()]);
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let directory = tempfile::tempdir().unwrap();
        let mut configuration = DaemonApplicationConfiguration::new(
            DaemonRuntimeService::new(configuration).unwrap(),
            directory.path().join("data"),
            directory.path().join("cache"),
        );
        let clock = Arc::new(FakeRuntimeClock::new(0));
        configuration.stream_clock = clock.clone();
        let application = DaemonApplication::new(configuration);
        Self { device_id, adapter, application, clock, subscription, video, touches, _directory: directory }
    }

    pub fn capture_count(&self) -> usize {
        let folder = trail_host::paths::TrailPaths::new(self.application.product_data_directory()).captures();
        std::fs::read_dir(folder).unwrap().count()
    }

    pub async fn open(&self, connection_id: &str, watch: bool) -> TrailResult<Arc<ScreenStreamController>> {
        self.application.open_screen_stream(connection_id, &self.device_id, &owner(), watch).await
    }

    /// Lets the daemon wait out its next pause between two attempts.
    pub async fn wait_out_a_pause(&self) {
        let paused = tokio::time::timeout(Duration::from_secs(10), self.clock.wait_for_pending_sleeps(1));
        paused.await.expect("the daemon tries again");
        self.clock.advance_by(PAUSE_NANOSECONDS);
    }

    pub fn session(&self) -> SessionSnapshot {
        self.application.session_snapshots().unwrap().remove(0)
    }

    /// The phases of every frame that reached the device, by gesture.
    pub fn touched(&self) -> Vec<(String, InteractivePointerPhase)> {
        let touches = self.touches.lock().unwrap_or_else(PoisonError::into_inner);
        touches.iter().map(|event| (event.gesture_id.clone(), event.phase())).collect()
    }

    pub fn last_touch(&self) -> InteractivePointerEvent {
        self.touches.lock().unwrap_or_else(PoisonError::into_inner).last().cloned().unwrap()
    }
}

pub fn owner() -> SessionOwnerRequest {
    SessionOwnerRequest::new(SessionClientKind::Desktop, "stream-tests", "screen.stream", "stream-test", None).unwrap()
}

/// One frame of `gesture`: each finger's id, phase and horizontal place.
pub fn frame(gesture: &str, sequence: u64, fingers: &[(u8, InteractivePointerPhase, f64)]) -> InteractivePointerEvent {
    let contact = |&(id, phase, x): &(u8, InteractivePointerPhase, f64)| {
        InteractivePointerContact::new(id, phase, NormalizedPoint::new(x, 0.5).unwrap()).unwrap()
    };
    InteractivePointerEvent::new(gesture, sequence, fingers.iter().map(contact).collect()).unwrap()
}

pub fn stale() -> TrailError {
    TrailError::new(TrailErrorCode::SessionStale, "The screen stream's transport went away.").retryable(true)
}
