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
    video_open: AtomicBool,
    video_count: AtomicUsize,
    next_picture: Notify,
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
    fn supports_video(&self) -> bool {
        true
    }

    async fn video(&self) -> TrailResult<Box<dyn Video>> {
        if self.engine.video_open.swap(true, Ordering::SeqCst) {
            return Err(unavailable("only_one_encoder"));
        }
        self.engine.video_count.fetch_add(1, Ordering::SeqCst);
        Ok(Box::new(TestVideo { engine: self.engine.clone(), initial: true }))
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

#[tokio::test]
async fn a_host_that_still_owns_the_session_must_drain_before_engine_disposal() {
    struct Host(AtomicBool);
    #[async_trait]
    impl InstanceRetirement for Host {
        async fn retire(&self, id: &DeviceId) -> TrailResult<()> {
            assert!(id.is_instance());
            if self.0.swap(false, Ordering::SeqCst) {
                return Err(cleanup_required());
            }
            Ok(())
        }
    }

    let (engine, registry) = host();
    let host: Arc<dyn InstanceRetirement> = Arc::new(Host(AtomicBool::new(true)));
    registry.bind_host(Arc::downgrade(&host));
    let id = registry.open(build()).await.unwrap().device_id;
    assert!(registry.discard(id.clone()).await.is_err());
    assert_eq!(engine.discards.load(Ordering::SeqCst), 0);
    assert_eq!(registry.list()[0].state, InstanceState::CleanupRequired);
    registry.discard(id).await.unwrap();
    assert_eq!(engine.discards.load(Ordering::SeqCst), 1);
    assert!(registry.list().is_empty());
}

#[test]
fn a_capture_requires_the_right_digest_dimensions_and_decodable_pixels() {
    use trail_runtime::{ScreenPixelSize, ScreenRect};
    let geometry = |width: i64| {
        ScreenGeometry::new(
            ScreenRect::new(0., 0., width as f64, 8.).unwrap(),
            Some(ScreenPixelSize::new(width, 8).unwrap()),
            1.,
            None,
            None,
            None,
        )
        .unwrap()
    };
    let mut buffer = std::io::Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(16, 8).write_to(&mut buffer, image::ImageFormat::Png).unwrap();
    let png = buffer.into_inner();
    let digest = format!("{:x}", Sha256::digest(&png));
    let valid = decode(png.clone(), geometry(16), Some(&digest)).unwrap();
    assert_eq!(valid.screenshot.png, png);
    assert_eq!((valid.pixels.width(), valid.pixels.height()), (16, 8));
    assert!(decode(png.clone(), geometry(16), Some(&"a".repeat(64))).is_err());
    assert!(decode(png.clone(), geometry(15), None).is_err());
    assert!(decode(png[..33].to_vec(), geometry(16), None).is_err());
}

/// The initial snapshot belongs to the topic. Only later geometry changes need a wake-up.
#[test]
fn a_geometry_change_wakes_each_mirror_once() {
    use trail_runtime::{ScreenPixelSize, ScreenRect};
    let screen = |width: i64, scale: i64| {
        ScreenGeometry::new(
            ScreenRect::new(0., 0., width as f64, 800.).unwrap(),
            Some(ScreenPixelSize::new(width * scale, 800 * scale).unwrap()),
            scale as f64,
            None,
            None,
            None,
        )
        .unwrap()
    };
    let feed = crate::connection::GeometryFeed::default();
    let mut first = feed.subscribe();
    feed.record(screen(360, 3));
    let mut other = feed.subscribe();
    feed.record_frame(screen(360, 2));
    feed.record(screen(360, 3));
    assert_eq!(first.try_next(), None);
    assert_eq!(other.try_next(), None);
    feed.record_frame(screen(390, 2));
    feed.record(screen(390, 3));
    feed.record_frame(screen(390, 1));
    for observer in [&mut first, &mut other] {
        assert_eq!(observer.try_next(), Some(()));
        assert_eq!(observer.try_next(), None);
    }
    feed.record(screen(390, 2));
    assert_eq!(first.try_next(), Some(()));
}

/// The encoder admits only one live viewer. It sends nothing while the app is still.
struct TestVideo {
    engine: Arc<Engine>,
    initial: bool,
}

impl Drop for TestVideo {
    fn drop(&mut self) {
        self.engine.video_open.store(false, Ordering::SeqCst);
    }
}

#[async_trait]
impl Video for TestVideo {
    async fn frame(&mut self) -> TrailResult<Frame> {
        use trail_runtime::ScreenRect;
        let keyframe = std::mem::take(&mut self.initial);
        let annex_b = if keyframe {
            vec![0, 0, 0, 1, 0x67, 66, 0, 30, 0x80, 0, 0, 1, 0x68, 0x80, 0, 0, 1, 0x65, 0x80]
        } else {
            self.engine.next_picture.notified().await;
            vec![0, 0, 0, 1, 0x41, 0x80]
        };
        let geometry = ScreenGeometry::new(ScreenRect::new(0., 0., 320., 600.)?, None, 1., None, None, None)?;
        Ok(Frame { keyframe, annex_b, geometry })
    }
}

#[tokio::test]
async fn a_mirror_and_a_recorder_share_one_encoder_and_stop_independently() {
    use crate::hub::{Consumer, Hub};
    use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamChunkKind as Kind, ScreenStreamEvent};

    async fn read(viewer: &Arc<dyn PlatformScreenStreamSubscription>) -> (Kind, u64) {
        let result = tokio::time::timeout(std::time::Duration::from_secs(2), viewer.next()).await.unwrap().unwrap();
        let Some(ScreenStreamEvent::Chunk(chunk)) = result else { panic!("missing picture") };
        (chunk.kind, chunk.sequence)
    }

    let engine = Arc::new(Engine::default());
    let closed = CancellationToken::new();
    let control = Arc::new(Control { engine: engine.clone(), ended: closed.clone() });
    assert!(control.operations().contains(&"start_video".to_owned()));
    let hub = Hub::default();
    let subscribe = |kind| {
        hub.subscribe(kind, control.clone(), closed.child_token(), Arc::new(FakeRuntimeClock::new(1)), Arc::default())
    };
    let mirror = subscribe(Consumer::Mirror).await.unwrap();
    assert_eq!(read(&mirror).await, (Kind::Configuration, 1));
    assert_eq!(read(&mirror).await, (Kind::Keyframe, 2));
    let recorder = subscribe(Consumer::Recorder).await.unwrap();
    for view in [&mirror, &recorder] {
        assert_eq!(read(view).await, (Kind::Configuration, 3));
        assert_eq!(read(view).await, (Kind::Keyframe, 4));
    }
    engine.next_picture.notify_one();
    assert_eq!(read(&recorder).await, (Kind::Delta, 5));
    assert_eq!(read(&mirror).await, (Kind::Delta, 5));
    recorder.cancel();
    assert!(recorder.next().await.unwrap().is_none());
    engine.next_picture.notify_one();
    assert_eq!(read(&mirror).await, (Kind::Delta, 6));
    drop(mirror);

    let next = subscribe(Consumer::Recorder).await.unwrap();
    assert_eq!(read(&next).await, (Kind::Configuration, 1));
    assert_eq!(read(&next).await, (Kind::Keyframe, 2));
    let second = subscribe(Consumer::Mirror).await.unwrap();
    assert_eq!(read(&second).await, (Kind::Configuration, 3));
    assert_eq!(read(&second).await, (Kind::Keyframe, 4));
    drop(second);
    assert_eq!(read(&next).await, (Kind::Configuration, 3));
    assert_eq!(read(&next).await, (Kind::Keyframe, 4));
    engine.next_picture.notify_one();
    assert_eq!(read(&next).await, (Kind::Delta, 5));
    closed.cancel();
    hub.stop().await;
    assert!(next.next().await.unwrap().is_none());
    assert!(!engine.video_open.load(Ordering::SeqCst));
    assert_eq!(engine.video_count.load(Ordering::SeqCst), 4);
}
