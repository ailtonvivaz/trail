//! A clock for the settle and poll windows, and the screen most fixtures share.

use std::future::Future;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{RuntimeClock, SharedClock, TrailError, TrailResult};
use trail_runtime::{PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect};
use trail_session::testing::FakeIdGenerator;
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, SessionAdapter};

/// A sleep of up to a second ends at once and moves time to its deadline, so settle and poll
/// windows cost no wall time. A longer sleep (the policy deadlines) waits until it is dropped, like
/// a clock that never gets there.
pub struct ShortSleepRuntimeClock(Mutex<u64>);

impl ShortSleepRuntimeClock {
    const INSTANT_LIMIT_NANOSECONDS: u64 = 1_000_000_000;

    pub fn new(start: u64) -> Self {
        Self(Mutex::new(start))
    }
}

#[async_trait]
impl RuntimeClock for ShortSleepRuntimeClock {
    fn now(&self) -> u64 {
        *self.0.lock().unwrap()
    }

    async fn sleep_until(&self, deadline_nanoseconds: u64) {
        let remaining = {
            let mut current = self.0.lock().unwrap();
            if deadline_nanoseconds <= *current {
                return;
            }
            let remaining = deadline_nanoseconds - *current;
            if remaining <= Self::INSTANT_LIMIT_NANOSECONDS {
                *current = deadline_nanoseconds;
            }
            remaining
        };
        if remaining <= Self::INSTANT_LIMIT_NANOSECONDS {
            tokio::task::yield_now().await;
            return;
        }
        std::future::pending::<()>().await;
    }
}

/// A runtime over `adapter` on a `ShortSleepRuntimeClock` started at `start`, with counting ids.
pub fn short_sleep_runtime(daemon: &str, adapter: Arc<dyn SessionAdapter>, start: u64) -> Arc<RuntimeCoordinator> {
    let mut configuration = RuntimeCoordinatorConfiguration::new(daemon, vec![adapter]);
    configuration.clock = Arc::new(ShortSleepRuntimeClock::new(start)) as SharedClock;
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    RuntimeCoordinator::new(configuration).unwrap()
}

/// A 100 x 200 point screen at scale 2.
pub fn small_geometry() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap(),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        None,
        None,
        None,
    )
    .unwrap()
}

/// The signature and header of a PNG of `width` x `height`, as the screenshot of `geometry`.
pub fn screenshot(width: u32, height: u32, geometry: ScreenGeometry) -> PlatformScreenshot {
    let mut bytes = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13];
    bytes.extend_from_slice(b"IHDR");
    bytes.extend_from_slice(&width.to_be_bytes());
    bytes.extend_from_slice(&height.to_be_bytes());
    PlatformScreenshot::new(bytes, geometry, "a".repeat(64)).unwrap()
}

/// The error of an operation that must fail.
pub async fn capture_trail_error<T>(operation: impl Future<Output = TrailResult<T>>) -> TrailError {
    match operation.await {
        Ok(_) => panic!("The operation should have failed with TrailError."),
        Err(error) => error,
    }
}
