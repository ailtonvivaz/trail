use super::*;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use tokio::sync::Notify;
use trail_base::testing::FakeRuntimeClock;

#[derive(Default)]
struct Engine {
    opened: Notify,
    pause_open: AtomicBool,
    discarded: Notify,
    discards: AtomicUsize,
    fail_once: AtomicBool,
}

struct Control {
    engine: Arc<Engine>,
    ended: CancellationToken,
}

struct Adapter(Arc<Engine>);

#[async_trait]
impl InstanceEngine for Adapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosInstance
    }
    async fn recover(&self) -> TrailResult<()> {
        Ok(())
    }
    async fn open(&self, _: &Path, _: &DeviceId, cancel: CancellationToken) -> TrailResult<OpenedInstance> {
        self.0.opened.notify_one();
        if self.0.pause_open.load(Ordering::SeqCst) {
            // The engine has admitted the launch just as the client disconnects.
            cancel.cancelled().await;
        }
        Ok(OpenedInstance {
            application_id: "com.example.app".into(),
            engine: "test".into(),
            version: "1".into(),
            control: Arc::new(Control { engine: self.0.clone(), ended: CancellationToken::new() }),
        })
    }
}

#[async_trait]
impl InstanceControl for Control {
    fn ended(&self) -> CancellationToken {
        self.ended.clone()
    }
    async fn geometry(&self) -> TrailResult<ScreenGeometry> {
        unreachable!()
    }
    async fn tree(&self) -> TrailResult<Surface> {
        unreachable!()
    }
    async fn screenshot(&self) -> TrailResult<VerifiedCapture> {
        unreachable!()
    }
    async fn tap(&self, _: &Surface, _: NormalizedPoint) -> TrailResult<()> {
        unreachable!()
    }
    async fn discard(&self) -> TrailResult<()> {
        self.engine.discards.fetch_add(1, Ordering::SeqCst);
        self.ended.cancel();
        if self.engine.fail_once.swap(false, Ordering::SeqCst) {
            return Err(cleanup_required());
        }
        self.engine.discarded.notify_one();
        Ok(())
    }
}

fn host() -> (Arc<Engine>, Arc<Instances>) {
    let state = Arc::new(Engine::default());
    let engine = Arc::new(Adapter(state.clone()));
    (state, Instances::new(vec![engine], Arc::new(FakeRuntimeClock::new(1))))
}

fn build() -> PathBuf {
    std::env::temp_dir().join("Example.app")
}

#[tokio::test]
async fn a_dropped_open_rolls_back_the_launch_before_releasing_the_slot() {
    let (engine, registry) = host();
    engine.pause_open.store(true, Ordering::SeqCst);
    let task = tokio::spawn({
        let registry = registry.clone();
        async move { registry.open(build()).await }
    });
    engine.opened.notified().await;
    assert_eq!(registry.open(build()).await.unwrap_err().code, TrailErrorCode::ClaimConflict);
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    engine.discarded.notified().await;
    registry.shutdown().await.unwrap();
    assert!(registry.list().is_empty());
    assert_eq!(engine.discards.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn one_explicit_id_is_visible_to_sessions_but_never_system_discovery() {
    let (engine, registry) = host();
    let id = registry.open(build()).await.unwrap().device_id;
    assert!(registry.device(&id).is_some());
    assert!(registry.adapters()[0].discover_devices().await.unwrap().is_empty());
    assert_eq!(registry.open(build()).await.unwrap_err().code, TrailErrorCode::ClaimConflict);
    let removal = registry.discard(id.clone());
    assert!(registry.device(&id).is_none());
    assert_eq!(registry.list()[0].state, InstanceState::Discarding);
    removal.await.unwrap();
    let next = registry.open(build()).await.unwrap().device_id;
    assert_ne!(next, id);
    registry.discard(id.clone()).await.unwrap();
    assert!(registry.device(&id).is_none());
    assert!(registry.device(&next).is_some());
    registry.shutdown().await.unwrap();
    assert!(registry.list().is_empty());
    assert_eq!(engine.discards.load(Ordering::SeqCst), 2);
    assert_eq!(registry.open(build()).await.unwrap_err().code, TrailErrorCode::Cancelled);
}

#[tokio::test]
async fn failed_cleanup_withdraws_operations_and_retains_the_id_for_retry() {
    let (engine, registry) = host();
    let id = registry.open(build()).await.unwrap().device_id;
    engine.fail_once.store(true, Ordering::SeqCst);
    assert!(registry.discard(id.clone()).await.is_err());
    assert!(registry.device(&id).is_none());
    assert_eq!(registry.list()[0].state, InstanceState::CleanupRequired);
    assert!(registry.list()[0].operations.is_empty());
    assert_eq!(registry.open(build()).await.unwrap_err().code, TrailErrorCode::ClaimConflict);
    registry.discard(id).await.unwrap();
    assert!(registry.list().is_empty());
    assert_eq!(engine.discards.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn a_missing_engine_or_an_ambiguous_path_does_not_touch_another_adapter() {
    let (engine, registry) = host();
    assert_eq!(
        registry.open(build().with_extension("apk")).await.unwrap_err().code,
        TrailErrorCode::CapabilityUnavailable
    );
    for path in ["Example.app", "Example.apk", "https://example.com/app.apk"] {
        assert_eq!(registry.open(path.into()).await.unwrap_err().code, TrailErrorCode::InvalidArgument);
    }
    assert_eq!(engine.discards.load(Ordering::SeqCst), 0);
}
