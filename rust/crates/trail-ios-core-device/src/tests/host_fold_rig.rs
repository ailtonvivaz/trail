//! The virtual clock and the controller under test.

use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::mpsc;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{EventStream, OnDrop, RuntimeClock};
use trail_device::{DeviceFoldChangeRequest, DeviceFoldState, DeviceFoldTarget, DevicePose};
use trail_runtime::{DevicePhysicalOrientation, ScreenGeometry};

use super::host_fold_device::{FakeConfig, FakeFoldDevice};
use crate::*;

/// The controller's poll and sweep frame.
pub const POLL: Duration = Duration::from_millis(5);

#[derive(Debug, Clone, Copy)]
pub struct Sleep {
    pub deadline: u64,
    duration: u64,
}

impl Sleep {
    pub fn is_poll(&self) -> bool {
        self.duration <= POLL.as_nanos() as u64
    }
}

#[derive(Default)]
struct Sleepers {
    next_id: u64,
    pending: HashMap<u64, Sleep>,
    listener: Option<mpsc::UnboundedSender<Sleep>>,
}

/// A virtual clock that also reports every sleep to whoever listens, so a test waits for the next
/// sleep (an event) instead of looking for one.
pub struct TestClock {
    pub virtual_clock: FakeRuntimeClock,
    sleepers: Mutex<Sleepers>,
}

impl TestClock {
    fn new() -> Arc<Self> {
        Arc::new(Self { virtual_clock: FakeRuntimeClock::new(1_000_000_000), sleepers: Mutex::default() })
    }

    /// The sleeps from now on, the ones still pending first.
    fn listen(&self) -> mpsc::UnboundedReceiver<Sleep> {
        let (sender, receiver) = mpsc::unbounded_channel();
        let mut sleepers = self.sleepers.lock().unwrap();
        for sleep in sleepers.pending.values() {
            sender.send(*sleep).unwrap();
        }
        sleepers.listener = Some(sender);
        receiver
    }

    fn uptime(self: &Arc<Self>) -> IosUptime {
        let clock = self.clone();
        Arc::new(move || clock.now() as f64 / 1_000_000_000.0)
    }
}

#[async_trait]
impl RuntimeClock for TestClock {
    fn now(&self) -> u64 {
        self.virtual_clock.now()
    }

    async fn sleep_until(&self, deadline_nanoseconds: u64) {
        let sleep = Sleep { deadline: deadline_nanoseconds, duration: deadline_nanoseconds.saturating_sub(self.now()) };
        let id = {
            let mut sleepers = self.sleepers.lock().unwrap();
            sleepers.next_id += 1;
            let id = sleepers.next_id;
            sleepers.pending.insert(id, sleep);
            if let Some(listener) = &sleepers.listener {
                // A listener that stopped is gone; nobody waits for this sleep then.
                let _ = listener.send(sleep);
            }
            id
        };
        let _done = OnDrop::new(|| {
            self.sleepers.lock().unwrap().pending.remove(&id);
        });
        self.virtual_clock.sleep_until(deadline_nanoseconds).await;
    }
}

pub struct Rig {
    pub clock: Arc<TestClock>,
    pub device: Arc<FakeFoldDevice>,
    pub controller: Arc<IosHostFoldController>,
}

/// Timeouts are generous (virtual) so a reading that arrives a few scheduler turns late is never
/// mistaken for a timeout; the tests that expect one shorten it through `adjust`.
pub fn rig_with(config: FakeConfig, adjust: impl FnOnce(&mut IosHostFoldTiming)) -> Rig {
    let clock = TestClock::new();
    let device = FakeFoldDevice::new(clock.clone(), clock.uptime(), config);
    let mut timing = IosHostFoldTiming {
        read_settle_timeout: Duration::from_secs(60),
        hinge_reach_timeout: Duration::from_secs(60),
        panel_settle_timeout: Duration::from_secs(60),
        poll: POLL,
        sweep_frame: POLL,
        ..Default::default()
    };
    adjust(&mut timing);
    let controller = IosHostFoldController::with(
        device.clone(),
        IosFoldPanelLayout::IPHONE_DUO,
        IosLitPanelSettlePolicy { settle_seconds: 0.05, ..Default::default() },
        timing,
        clock.uptime(),
        clock.clone(),
    );
    Rig { clock, device, controller }
}

pub fn rig(config: FakeConfig) -> Rig {
    rig_with(config, |_| {})
}

impl Rig {
    /// Runs `operation`, handing every sleep it causes to `answer`.
    pub async fn answering<T, F: Future<Output = ()>>(
        &self,
        operation: impl Future<Output = T>,
        mut answer: impl FnMut(Sleep) -> F,
    ) -> T {
        let mut sleeps = self.clock.listen();
        tokio::pin!(operation);
        loop {
            tokio::select! {
                biased;
                result = &mut operation => return result,
                Some(sleep) = sleeps.recv() => answer(sleep).await,
            }
        }
    }

    /// Runs `operation`, moving the clock over the controller's polls and sweep frames.
    pub async fn run<T>(&self, operation: impl Future<Output = T>) -> T {
        self.answering(operation, |sleep| async move {
            if sleep.is_poll() {
                tokio::task::yield_now().await;
                self.clock.virtual_clock.advance_to(sleep.deadline);
            }
        })
        .await
    }

    pub async fn read(&self) -> DeviceFoldState {
        self.run(self.controller.state()).await.unwrap()
    }

    pub async fn change(&self, target: DeviceFoldTarget) -> DeviceFoldState {
        self.change_held(target, None, 0).await
    }

    pub async fn change_held(
        &self,
        target: DeviceFoldTarget,
        orientation: Option<DevicePhysicalOrientation>,
        sweep: u64,
    ) -> DeviceFoldState {
        let request = DeviceFoldChangeRequest::new(target, orientation, sweep).unwrap();
        self.run(self.controller.change(request)).await.unwrap()
    }

    /// Returns once the hinge reading, the display report (and the motion state, when
    /// `orientation` names the one it sends) of the first subscription are in.
    pub async fn ready_held(&self, orientation: Option<DevicePhysicalOrientation>) -> DeviceFoldState {
        let mut signals = self.controller.changes().await.unwrap();
        loop {
            let state = self.read().await;
            let oriented = match orientation {
                Some(orientation) => state.orientation == Some(orientation),
                None => state.orientation.is_some(),
            };
            if state.hinge_angle_degrees.is_some() && oriented {
                break;
            }
            if signals.next().await.is_none() {
                break;
            }
        }
        self.run(self.controller.screen_geometry()).await.unwrap();
        self.read().await
    }

    pub async fn ready(&self) -> DeviceFoldState {
        self.ready_held(None).await
    }

    /// Reads on every signal until the reading shows `orientation`.
    pub async fn read_until_held(
        &self,
        signals: &mut EventStream<()>,
        orientation: DevicePhysicalOrientation,
    ) -> DeviceFoldState {
        let mut state = self.read().await;
        while state.orientation != Some(orientation) {
            if signals.next().await.is_none() {
                break;
            }
            state = self.read().await;
        }
        state
    }
}

pub fn pose(pose: DevicePose) -> DeviceFoldTarget {
    DeviceFoldTarget::Pose(pose)
}

/// A geometry observer and what it was told.
pub fn observe() -> (IosGeometryObserver, mpsc::UnboundedReceiver<ScreenGeometry>) {
    let (publish, published) = mpsc::unbounded_channel();
    let observer: IosGeometryObserver = Arc::new(move |geometry| {
        let _ = publish.send(geometry);
    });
    (observer, published)
}
