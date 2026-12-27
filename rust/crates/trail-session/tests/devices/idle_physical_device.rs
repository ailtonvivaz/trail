//! A physical device nobody uses is let go by the Runtime's own watch: no client asks for it.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{Buffering, DeviceId, EventSender, RuntimeClock, SharedClock, event_stream};
use trail_device::{DeviceDescriptor, DeviceObservedState};
use trail_runtime::{DeviceUsageState, SessionClientKind};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionHandle};

use crate::devices::ownership_registry::RecordingOwnershipRegistry;
use crate::devices::support::{device_id, owner, started_device, started_phone};
use crate::devices::waiting::eventually;

const SECOND: u64 = 1_000_000_000;
const WATCH: u64 = RuntimePolicy::DEFAULT.device_power_watch_interval_nanoseconds;

struct Fixture {
    device_id: DeviceId,
    adapter: Arc<FakeSessionAdapter>,
    clock: Arc<FakeRuntimeClock>,
    registry: Arc<RecordingOwnershipRegistry>,
    runtime: Arc<RuntimeCoordinator>,
    /// The watch's signals: no device changes in these tests.
    _changes: EventSender<()>,
}

impl Fixture {
    fn new(device: DeviceDescriptor) -> Self {
        let device_id = device.device_id.clone();
        let namespace = device_id.namespace();
        let adapter =
            Arc::new(FakeSessionAdapter::with_fixtures("fake-idle", namespace, vec![device], None, None, None));
        adapter.set_live_power_state(Some(DeviceObservedState::Started), &device_id);
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let registry = RecordingOwnershipRegistry::new();
        let mut configuration = RuntimeCoordinatorConfiguration::new("daemon-idle", vec![adapter.clone()]);
        configuration.clock = clock.clone() as SharedClock;
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        configuration.ownership = registry.clone();
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        let (changes, stream) = event_stream(Buffering::Unbounded);
        runtime.start_power_watch(stream);
        Self { device_id, adapter, clock, registry, runtime, _changes: changes }
    }

    async fn open(&self, kind: SessionClientKind, operation: &str) -> SessionHandle {
        let owner = owner(kind, "idle-tests", operation, &format!("correlation-{operation}"));
        self.runtime.open_session(&self.device_id, &owner).await.unwrap()
    }

    async fn command(&self) {
        self.open(SessionClientKind::Cli, "tap").await.close();
    }

    /// Lets `seconds` go by, one turn of the watch after the other.
    async fn pass(&self, seconds: u64) {
        for _ in 0..seconds * SECOND / WATCH {
            self.clock.advance_to_sleep_until(self.clock.now() + WATCH).await;
        }
        // The watch sleeps again only once its last turn is over.
        self.clock.wait_for_sleep_until(self.clock.now() + WATCH).await;
    }

    fn is_open(&self) -> bool {
        !self.runtime.session_snapshots().is_empty()
    }
}

#[tokio::test]
async fn a_phone_is_let_go_five_minutes_after_its_last_command_whoever_reads_it_and_the_next_one_opens_it() {
    let fixture = Fixture::new(started_phone("idle", "boot-idle"));
    fixture.command().await;
    let reader = fixture.open(SessionClientKind::Daemon, "observe").await;
    fixture.pass(200).await;
    fixture.command().await;

    fixture.pass(295).await;
    // A reader that comes and goes is no use of the phone.
    fixture.open(SessionClientKind::Desktop, "visit").await.close();
    assert!(fixture.is_open());
    reader.access().ping().await.unwrap();

    fixture.pass(5).await;
    eventually(async || !fixture.is_open()).await;
    assert_eq!(fixture.adapter.active_session_count(), 0);
    assert!(!fixture.registry.owns(&fixture.device_id));
    reader.access().ping().await.unwrap_err();
    reader.close();

    fixture.pass(600).await;
    assert_eq!(fixture.adapter.create_count(), 1);
    fixture.command().await;
    assert_eq!(fixture.adapter.create_count(), 2);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_client_still_at_work_or_a_request_for_the_phone_keeps_it() {
    let fixture = Fixture::new(started_phone("idle", "boot-idle"));
    let recording = fixture.open(SessionClientKind::Mcp, "record").await;
    fixture.pass(600).await;
    recording.access().ping().await.unwrap();
    recording.close();
    fixture.pass(295).await;
    assert!(fixture.is_open());

    fixture.runtime.use_device(&fixture.device_id, Duration::from_secs(30)).await.unwrap();
    fixture.pass(600).await;
    let usage = fixture.runtime.device_usage().remove(&fixture.device_id).unwrap();
    assert_eq!(usage.state, DeviceUsageState::InUse);
    assert_eq!(fixture.adapter.create_count(), 1);
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_simulator_keeps_its_session_however_long_it_is_idle() {
    let fixture = Fixture::new(started_device(&device_id("idle"), "boot-idle"));
    fixture.command().await;

    fixture.pass(3_600).await;

    assert!(fixture.is_open());
    fixture.command().await;
    assert_eq!(fixture.adapter.create_count(), 1);
    fixture.runtime.shutdown().await;
}
