use super::*;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use tokio::sync::Notify;
use trail_base::testing::FakeRuntimeClock;

#[test]
fn instance_presentation_trims_names_and_rejects_unusable_labels() {
    use trail_application::{ApplicationDetails, InstalledApplication};
    let app = InstalledApplication::new(
        "com.example.app",
        "  Example App ",
        true,
        Some("/Users/dev/Example.app".into()),
        Some("1.0".into()),
        Some("21".into()),
    )
    .unwrap();
    let mut info = ApplicationDetails::new(app);
    info.data_container_path = Some("/Users/dev/Data".into());
    info.url_schemes = vec!["exampleapp".into(), "bad scheme".into(), "/a/path".into()];
    info.link_domains = vec!["example.com".into(), "file:///private".into()];
    let result = InstanceApplication::from_build(info, None).details.unwrap();
    assert_eq!(result.application.name, "Example App");
    assert_eq!(result.application.version.as_deref(), Some("1.0"));
    assert_eq!(result.application.build.as_deref(), Some("21"));
    assert!(!result.application.is_system);
    assert!(result.application.bundle_path.is_none() && result.data_container_path.is_none());
    assert_eq!(result.url_schemes, ["exampleapp"]);
    assert_eq!(result.link_domains, ["example.com"]);
    for label in ["  ".to_owned(), "Example\nApp".into(), "x".repeat(513), "/a/path".into()] {
        assert!(InstanceApplication::display_name(&label).is_none());
    }
}

#[derive(Default)]
struct Engine {
    recoveries: AtomicUsize,
    live: std::sync::Mutex<std::collections::BTreeMap<DeviceId, CancellationToken>>,
    pause_discard: AtomicBool,
    disposing: Notify,
    release: Notify,
    opened: Notify,
    pause_open: AtomicBool,
    discarded: Notify,
    discards: AtomicUsize,
    fail_once: AtomicBool,
    video_open: AtomicBool,
    video_count: AtomicUsize,
    buffered_audio: AtomicBool,
    video_disconnects: AtomicUsize,
    bad_video: AtomicBool,
    next_picture: Notify,
    rates: std::sync::Mutex<Vec<Option<u8>>>,
    rated: Notify,
    refuse_rate: AtomicBool,
}

struct Control {
    metro: bool,
    engine: Arc<Engine>,
    ended: CancellationToken,
}

struct Adapter(Arc<Engine>, DeviceNamespace);

#[async_trait]
impl InstanceEngine for Adapter {
    fn namespace(&self) -> DeviceNamespace {
        self.1
    }
    async fn recover(&self) -> TrailResult<()> {
        self.0.recoveries.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
    async fn open(
        &self,
        _: &Path,
        id: &DeviceId,
        options: LaunchOptions,
        cancel: CancellationToken,
    ) -> TrailResult<OpenedInstance> {
        self.0.buffered_audio.store(options.capture_audio, Ordering::SeqCst);
        let pause = self.0.pause_open.swap(false, Ordering::SeqCst);
        self.0.opened.notify_one();
        if pause {
            // The engine has admitted the launch just as the client disconnects.
            cancel.cancelled().await;
        }
        let ended = CancellationToken::new();
        self.0.live.lock().unwrap().insert(id.clone(), ended.clone());
        Ok(OpenedInstance {
            application_id: "com.example.app".into(),
            engine: "test".into(),
            version: "1".into(),
            offline: options.offline.unwrap_or(false),
            control: Arc::new(Control { metro: options.metro, engine: self.0.clone(), ended }),
        })
    }
}

#[async_trait]
impl InstanceControl for Control {
    fn ended(&self) -> CancellationToken {
        self.ended.clone()
    }
    fn features(&self) -> Vec<Feature> {
        if self.metro { vec![Feature::Metro] } else { vec![] }
    }
    fn supports_video(&self) -> bool {
        true
    }

    async fn video(&self) -> TrailResult<Box<dyn Video>> {
        if self.engine.video_open.swap(true, Ordering::SeqCst) {
            return Err(unavailable("only_one_encoder"));
        }
        self.engine.video_count.fetch_add(1, Ordering::SeqCst);
        // A new channel starts at every picture.
        self.engine.rates.lock().unwrap().push(None);
        self.engine.rated.notify_one();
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
        if self.engine.pause_discard.swap(false, Ordering::SeqCst) {
            self.engine.disposing.notify_one();
            self.engine.release.notified().await;
        }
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
    let engine = Arc::new(Adapter(state.clone(), DeviceNamespace::IosInstance));
    (state, Instances::new(vec![engine], Arc::new(FakeRuntimeClock::new(1))))
}

fn build() -> PathBuf {
    std::env::temp_dir().join("Example.app")
}

#[tokio::test]
async fn metro_observations_follow_one_app_across_relaunch_and_end_at_discard() {
    let (_, registry) = host();
    let open =
        || registry.open_configured(build(), OpenOptions { port: Some(4333), metro: true, ..Default::default() });
    let first = open().await.unwrap();
    let second = open().await.unwrap();
    let native = registry.open_with_port(build(), Some(4333)).await.unwrap();
    assert!(registry.metro_exits(&native.device_id, &native.application_id).is_err());
    assert_eq!(
        registry.metro_exits(&first.device_id, "com.example.other").err().unwrap().code,
        TrailErrorCode::ApplicationNotInstalled,
    );
    let watcher = |app: &Instance| registry.metro_exits(&app.device_id, &app.application_id).unwrap();
    let original = Arc::downgrade(&watcher(&first));
    let mut changes = registry.app_relaunches(&first.device_id).unwrap();
    let mut peer = registry.app_relaunches(&second.device_id).unwrap();
    registry.events(&first.device_id).unwrap().did_relaunch();
    assert_eq!(changes.try_next(), Some(()));
    assert_eq!(peer.try_next(), None);
    assert!(Arc::ptr_eq(&original.upgrade().unwrap(), &watcher(&first)));
    assert!(!Arc::ptr_eq(&watcher(&first), &watcher(&second)));
    registry.discard(first.device_id.clone()).await.unwrap();
    assert!(original.upgrade().is_none());
    assert!(registry.metro_exits(&first.device_id, &first.application_id).is_err());
    assert!(registry.metro_exits(&second.device_id, &second.application_id).is_ok());
    registry.shutdown().await.unwrap();
}

#[tokio::test]
async fn loopback_access_is_an_explicit_per_launch_option_for_both_engines() {
    let (engine, registry) = host();
    for value in [-1, 0, 65536, i64::MAX] {
        let error = registry.open_with_port(build(), Some(value)).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    }
    let own = trail_host::OwnPort::hold(4998).unwrap();
    for port in [4998, 5037, 5554, 5555, 5682, 8554, 8556, 8682] {
        let error = registry.open_with_port(build(), Some(port)).await.unwrap_err();
        assert_eq!(error.detail_value("reason"), Some("instance_reserved_port"), "{port}");
    }
    assert!(engine.live.lock().unwrap().is_empty());
    drop(own);
    let apk = Arc::new(Adapter(engine.clone(), DeviceNamespace::AndroidInstance));
    let android = Instances::new(vec![apk], Arc::new(FakeRuntimeClock::new(1)));
    let missing_port =
        registry.open_configured(build(), OpenOptions { metro: true, ..Default::default() }).await.unwrap_err();
    assert_eq!(missing_port.detail_value("reason"), Some("instance_metro_port"));
    let unsupported = android
        .open_configured(
            build().with_extension("apk"),
            OpenOptions { port: Some(4333), metro: true, ..Default::default() },
        )
        .await
        .unwrap_err();
    assert_eq!(unsupported.detail_value("reason"), Some("instance_metro_identity"));
    assert!(engine.live.lock().unwrap().is_empty());
    let opened = android.open_with_port(build().with_extension("apk"), Some(4333)).await.unwrap();
    assert_eq!(opened.loopback_port.unwrap().get(), 4333);
    android.shutdown().await.unwrap();
    let selected = registry.open_with_port(build(), Some(65535)).await.unwrap();
    let another = registry.open(build()).await.unwrap();
    assert_eq!(selected.loopback_port.unwrap().get(), 65535);
    assert_eq!(another.loopback_port, None);
    assert!(registry.list().contains(&selected));
    let freed = registry.open_with_port(build(), Some(4998)).await.unwrap();
    assert_eq!(freed.loopback_port.unwrap().get(), 4998);
    assert!(trail_host::OwnPort::hold(4998).is_err(), "Trail may not listen where an open app may connect");
    registry.discard(freed.device_id).await.unwrap();
    assert!(trail_host::OwnPort::hold(4998).is_ok());
    registry.shutdown().await.unwrap();
}

#[tokio::test]
async fn a_foldable_requires_an_android_engine_that_actually_admits_the_profile() {
    let (engine, registry) = host();
    let request = OpenOptions { foldable: true, ..Default::default() };
    let unsupported = registry.open_configured(build(), request).await.unwrap_err();
    assert_eq!(unsupported.detail_value("reason"), Some("instance_foldable_profile"));
    assert!(engine.live.lock().unwrap().is_empty());

    let apk = Arc::new(Adapter(engine.clone(), DeviceNamespace::AndroidInstance));
    let android = Instances::new(vec![apk], Arc::new(FakeRuntimeClock::new(1)));
    let ignored = android.open_configured(build().with_extension("apk"), request).await.unwrap_err();
    assert_eq!(ignored.detail_value("reason"), Some("instance_foldable_profile"));
    assert_eq!(engine.discards.load(Ordering::SeqCst), 1);
    assert!(android.list().is_empty());
    android.shutdown().await.unwrap();
    registry.shutdown().await.unwrap();
}

#[tokio::test]
async fn video_sound_is_scoped_to_the_selected_app_and_an_override_can_turn_it_off() {
    let (engine, registry) = host();
    let ordinary = registry.open(build()).await.unwrap();
    assert!(!engine.buffered_audio.load(Ordering::SeqCst));
    let selected = registry
        .open_configured(build(), OpenOptions { device_sound: Some(true), ..Default::default() })
        .await
        .unwrap();
    assert!(engine.buffered_audio.load(Ordering::SeqCst));
    assert_eq!(selected.device_sound, Some(true));
    let muted = registry
        .open_configured(build(), OpenOptions { device_sound: Some(false), default_sound: true, ..Default::default() })
        .await
        .unwrap();
    assert!(!engine.buffered_audio.load(Ordering::SeqCst));
    let unavailable = registry.require_sound_output(&ordinary.device_id).unwrap_err();
    assert_eq!(unavailable.code, TrailErrorCode::CapabilityUnavailable);
    assert!(!ordinary.operations.iter().any(|op| op.ends_with("_sound_output")));
    assert!(!registry.recording_sound(&ordinary.device_id, None, false).unwrap());
    assert!(registry.recording_sound(&selected.device_id, None, false).unwrap());
    assert!(!registry.recording_sound(&selected.device_id, Some(false), true).unwrap());
    assert!(!registry.recording_sound(&muted.device_id, None, true).unwrap());
    assert_eq!(
        registry.recording_sound(&muted.device_id, Some(true), false).unwrap_err().code,
        TrailErrorCode::CapabilityUnavailable
    );
    assert!(!ordinary.operations.iter().any(|s| s == "start_video.deviceSound"));
    registry.shutdown().await.unwrap();
}

#[tokio::test]
async fn cancelling_an_open_only_rolls_back_its_own_launch() {
    let (engine, registry) = host();
    engine.pause_open.store(true, Ordering::SeqCst);
    let task = tokio::spawn({
        let registry = registry.clone();
        async move { registry.open(build()).await }
    });
    engine.opened.notified().await;
    let sibling = registry.open(build()).await.unwrap();
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    engine.discarded.notified().await;
    assert_eq!(registry.list(), [sibling]);
    assert_eq!(engine.discards.load(Ordering::SeqCst), 1);
    registry.shutdown().await.unwrap();
    assert!(registry.list().is_empty());
    assert_eq!(engine.discards.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn copies_of_the_same_build_have_independent_sessions_and_never_enter_system_discovery() {
    let (engine, registry) = host();
    let id = registry.open(build()).await.unwrap().device_id;
    assert!(registry.device(&id).is_some());
    assert!(registry.adapters()[0].discover_devices().await.unwrap().is_empty());
    let next = registry.open(build()).await.unwrap().device_id;
    assert_ne!(next, id);
    assert_eq!(registry.list().len(), 2);
    let removal = registry.discard(id.clone());
    assert!(registry.device(&id).is_none());
    assert_eq!(registry.list().iter().find(|e| e.device_id == id).unwrap().state, InstanceState::Discarding);
    assert!(registry.device(&next).is_some());
    removal.await.unwrap();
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
    let other = registry.open(build()).await.unwrap();
    registry.discard(id).await.unwrap();
    assert_eq!(registry.list(), [other]);
    assert_eq!(engine.discards.load(Ordering::SeqCst), 2);
    registry.shutdown().await.unwrap();
    assert!(registry.list().is_empty());
    assert_eq!(engine.discards.load(Ordering::SeqCst), 3);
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
    impl InstanceLifecycle for Host {
        async fn started(&self, _: &Instance) {}

        async fn retire(&self, id: &DeviceId) -> TrailResult<()> {
            assert!(id.is_instance());
            if self.0.swap(false, Ordering::SeqCst) {
                return Err(cleanup_required());
            }
            Ok(())
        }
    }

    let (engine, registry) = host();
    let host: Arc<dyn InstanceLifecycle> = Arc::new(Host(AtomicBool::new(true)));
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

struct TestPacer(Arc<Engine>);

#[async_trait]
impl Pacer for TestPacer {
    async fn pace(&self, maximum_per_second: Option<u8>) -> TrailResult<()> {
        self.0.rates.lock().unwrap().push(maximum_per_second);
        self.0.rated.notify_one();
        if self.0.refuse_rate.swap(false, Ordering::SeqCst) { Err(disconnected()) } else { Ok(()) }
    }
}

#[async_trait]
impl Video for TestVideo {
    fn pacer(&self) -> Option<Arc<dyn Pacer>> {
        Some(Arc::new(TestPacer(self.engine.clone())))
    }

    async fn frame(&mut self) -> TrailResult<Frame> {
        use trail_runtime::ScreenRect;
        let keyframe = std::mem::take(&mut self.initial);
        let annex_b = if keyframe {
            vec![0, 0, 0, 1, 0x67, 66, 0, 30, 0x80, 0, 0, 1, 0x68, 0x80, 0, 0, 1, 0x65, 0x80]
        } else {
            self.engine.next_picture.notified().await;
            vec![0, 0, 0, 1, 0x41, 0x80]
        };
        if self.engine.bad_video.load(Ordering::SeqCst) {
            return Err(invalid_reply("video_header"));
        }
        if self
            .engine
            .video_disconnects
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |count| count.checked_sub(1))
            .is_ok()
        {
            return Err(disconnected());
        }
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
    let control = Arc::new(Control { metro: false, engine: engine.clone(), ended: closed.clone() });
    assert!(control.operations().contains(&"start_video".to_owned()));
    let events = SimulationEvents::default();
    let mut redraw = events.screen.changes(None);
    let hub = Hub::new(events.screen.clone());
    let subscribe = |kind| {
        hub.subscribe(kind, control.clone(), closed.child_token(), Arc::new(FakeRuntimeClock::new(1)), Arc::default())
    };
    let mirror = subscribe(Consumer::Mirror).await.unwrap();
    assert_eq!(read(&mirror).await, (Kind::Configuration, 1));
    assert_eq!(read(&mirror).await, (Kind::Keyframe, 2));
    assert_eq!(redraw.try_next(), Some(()));
    assert_eq!(engine.video_count.load(Ordering::SeqCst), 1);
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

#[tokio::test]
async fn the_engine_serves_the_most_demanding_viewer_and_a_recording_gets_every_picture() {
    use crate::hub::{Consumer, Hub};

    let engine = Arc::new(Engine::default());
    let closed = CancellationToken::new();
    let control = Arc::new(Control { metro: false, engine: engine.clone(), ended: closed.clone() });
    let hub = Hub::new(SimulationEvents::default().screen);
    let subscribe = |kind| {
        hub.subscribe(kind, control.clone(), closed.child_token(), Arc::new(FakeRuntimeClock::new(1)), Arc::default())
    };
    let rated = async |expected: Option<u8>| {
        let reached = async {
            while engine.rates.lock().unwrap().last() != Some(&expected) {
                engine.rated.notified().await;
            }
        };
        tokio::time::timeout(std::time::Duration::from_secs(2), reached).await.expect("the engine never got the rate");
    };

    let card = subscribe(Consumer::Mirror).await.unwrap();
    card.set_rate(Some(1));
    rated(Some(1)).await;

    let recorder = subscribe(Consumer::Recorder).await.unwrap();
    rated(None).await;
    recorder.cancel();
    rated(Some(1)).await;

    // A refused change must not leave a mirror in use slow: the next picture asks again.
    engine.refuse_rate.store(true, Ordering::SeqCst);
    card.set_rate(Some(30));
    rated(Some(30)).await;
    engine.rates.lock().unwrap().clear();
    engine.next_picture.notify_one();
    rated(Some(30)).await;

    card.set_rate(None);
    rated(None).await;
    closed.cancel();
    hub.stop().await;
}

#[tokio::test]
async fn closing_one_copy_never_serializes_the_others_or_repeats_recovery() {
    let (engine, registry) = host();
    let first = registry.open(build()).await.unwrap().device_id;
    engine.pause_discard.store(true, Ordering::SeqCst);
    let closing = registry.discard(first.clone());
    engine.disposing.notified().await;
    let duplicate = registry.discard(first.clone());
    let sibling = registry.open(build()).await.unwrap();
    let other = registry.open(build()).await.unwrap();
    registry.discard(other.device_id.clone()).await.unwrap();
    registry.recover().await;
    assert_eq!(engine.recoveries.load(Ordering::SeqCst), 1);
    assert!(registry.device(&first).is_none());
    assert!(registry.device(&sibling.device_id).is_some());
    engine.release.notify_one();
    closing.await.unwrap();
    duplicate.await.unwrap();
    registry.discard(other.device_id).await.unwrap();
    assert_eq!(registry.list(), [sibling]);
    assert_eq!(engine.discards.load(Ordering::SeqCst), 2);
    registry.shutdown().await.unwrap();
}

#[tokio::test]
async fn a_process_exit_only_retires_its_own_target() {
    let (engine, registry) = host();
    let first = registry.open(build()).await.unwrap();
    let other = registry.open(build()).await.unwrap();
    engine.live.lock().unwrap()[&first.device_id].cancel();
    engine.discarded.notified().await;
    registry.discard(first.device_id).await.unwrap();
    assert_eq!(registry.list(), [other]);
    registry.shutdown().await.unwrap();
}

#[tokio::test]
async fn shutdown_drains_every_launch_and_attempts_all_cleanups_even_when_one_fails() {
    let (engine, registry) = host();
    let count = 24;
    let mut copies = tokio::task::JoinSet::new();
    for _ in 0..count {
        let registry = registry.clone();
        copies.spawn(async move { registry.open(build()).await.unwrap().device_id });
    }
    let mut ids = std::collections::BTreeSet::new();
    while let Some(result) = copies.join_next().await {
        assert!(ids.insert(result.unwrap()));
    }
    assert_eq!(registry.list().len(), count);
    assert_eq!(engine.recoveries.load(Ordering::SeqCst), 1);
    engine.fail_once.store(true, Ordering::SeqCst);
    assert!(registry.shutdown().await.is_err());
    assert_eq!(engine.discards.load(Ordering::SeqCst), count);
    assert_eq!(registry.list().len(), 1);
    assert_eq!(registry.list()[0].state, InstanceState::CleanupRequired);
    registry.shutdown().await.unwrap();
    assert!(registry.list().is_empty());
    assert_eq!(engine.discards.load(Ordering::SeqCst), count + 1);
}

#[tokio::test]
async fn recovery_checks_each_owner_including_legacy_records_and_skips_engine_storage() {
    use std::fs;
    let root = std::env::temp_dir().join(uuid::Uuid::new_v4().simple().to_string());
    let a = DeviceId::new(DeviceNamespace::IosInstance, "a".repeat(32)).unwrap();
    let b = DeviceId::new(DeviceNamespace::IosInstance, "b".repeat(32)).unwrap();
    fs::create_dir(&root).unwrap();
    let first = owner_file(&root, &a).unwrap();
    let other = owner_file(&root, &b).unwrap();
    let legacy = root.join("owner.json");
    for file in [&first, &other, &legacy, &root.join("owner-incomplete.json")] {
        fs::write(file, b"test").unwrap();
    }
    fs::create_dir(root.join("state")).unwrap();
    fs::write(root.join("state/owner.json"), b"test").unwrap();
    assert!(check_owner(&first, b.native_identifier()).is_err());
    assert!(check_owner(&first, a.native_identifier()).is_ok());
    assert!(check_owner(&legacy, a.native_identifier()).is_ok());
    let mut seen = std::collections::BTreeSet::new();
    let result = recover_owners(&root, |file| {
        seen.insert(file.clone());
        std::future::ready(if file == first { Err(cleanup_required()) } else { Ok(()) })
    })
    .await;
    assert!(result.is_err());
    assert_eq!(seen, [first, other, legacy].into_iter().collect());
    fs::remove_dir_all(&root).unwrap();
}

#[tokio::test]
async fn app_context_follows_only_the_activity_of_this_instance() {
    use trail_application::ApplicationContextConnection;
    use trail_runtime::ApplicationSurface;
    let activity = Arc::new(SimulationEvents::default());
    let connection = connection::Connection::new(
        "com.example.app".into(),
        Arc::new(Control { metro: false, engine: Arc::default(), ended: CancellationToken::new() }),
        activity.clone(),
        1,
        Arc::new(FakeRuntimeClock::new(1)),
        Arc::new(trail_screen_recording::UnavailableScreenVideoSoundFiles),
    );
    let mut stream = connection.observe_application_context().await.unwrap();
    assert_eq!(connection.fixed_application_id(), Some("com.example.app"));
    let first = connection.reconcile_application_context().await.unwrap();
    assert_eq!(first.surface, ApplicationSurface::Application("com.example.app".into()));
    activity.activity(true);
    let home = stream.next().await.unwrap().unwrap();
    assert_eq!(home.surface, ApplicationSurface::Home);
    activity.activity(false);
    let back = stream.next().await.unwrap().unwrap();
    assert_eq!(back.surface, first.surface);
    assert!(first.sequence < home.sequence && home.sequence < back.sequence);
}

/// An engine whose home screen takes touches: any of them brings the app back, unless `stays`.
struct HomeScreen {
    stays: bool,
}

#[async_trait]
impl InstanceControl for HomeScreen {
    fn ended(&self) -> CancellationToken {
        CancellationToken::new()
    }
    fn features(&self) -> Vec<Feature> {
        vec![Feature::HomeScreen]
    }
    async fn pointer(&self, _: trail_runtime::InteractivePointerEvent) -> TrailResult<()> {
        Ok(())
    }
    async fn front(&self) -> TrailResult<trail_runtime::ApplicationSurface> {
        use trail_runtime::ApplicationSurface::{Application, Home};
        Ok(if self.stays { Home } else { Application("com.example.app".into()) })
    }
    async fn geometry(&self) -> TrailResult<ScreenGeometry> {
        unreachable!()
    }
    async fn tree(&self) -> TrailResult<Surface> {
        let viewport = trail_runtime::ScreenRect::new(0., 0., 400., 800.).unwrap();
        let geometry = ScreenGeometry::new(viewport, None, 2., None, None, None).unwrap();
        let observation = trail_runtime::PlatformPerceptionObservation::new("com.example.app", geometry, vec![]);
        Ok(Surface { observation, revision: 1, obstructions: None })
    }
    async fn screenshot(&self) -> TrailResult<VerifiedCapture> {
        unreachable!()
    }
    async fn tap(&self, _: &Surface, _: NormalizedPoint) -> TrailResult<()> {
        unreachable!()
    }
    async fn discard(&self) -> TrailResult<()> {
        unreachable!()
    }
}

#[tokio::test]
async fn the_home_screen_is_read_under_its_own_name_and_never_as_the_app() {
    use trail_application::ApplicationContextConnection;
    let activity = Arc::new(SimulationEvents::default());
    let connection = connection::Connection::new(
        "com.example.app".into(),
        Arc::new(HomeScreen { stays: true }),
        activity.clone(),
        1,
        Arc::new(FakeRuntimeClock::new(1)),
        Arc::new(trail_screen_recording::UnavailableScreenVideoSoundFiles),
    );
    for (background, front, other) in
        [(false, "com.example.app", connection::HOME), (true, connection::HOME, "com.example.app")]
    {
        activity.activity(background);
        assert_eq!(connection.read_elements(None).await.unwrap().0.application_id, front);
        assert!(connection.require_front(front).is_ok());
        assert_eq!(connection.require_front(other).unwrap_err().code, TrailErrorCode::ApplicationNotForeground);
        let context = connection.reconcile_application_context().await.unwrap();
        assert_eq!(context.home_application_id.as_deref(), Some(connection::HOME));
    }
}

#[tokio::test]
async fn a_touch_on_the_home_screen_reports_the_app_it_brought_back() {
    use trail_application::ApplicationContextConnection;
    use trail_runtime::{
        ApplicationSurface, InputConnection, InteractivePointerContact, InteractivePointerEvent,
        InteractivePointerPhase as Phase,
    };
    for stays in [false, true] {
        let activity = Arc::new(SimulationEvents::default());
        let connection = connection::Connection::new(
            "com.example.app".into(),
            Arc::new(HomeScreen { stays }),
            activity.clone(),
            1,
            Arc::new(FakeRuntimeClock::new(1)),
            Arc::new(trail_screen_recording::UnavailableScreenVideoSoundFiles),
        );
        activity.activity(true);
        for (sequence, phase) in [(1, Phase::Began), (2, Phase::Ended)] {
            let contact = InteractivePointerContact::new(0, phase, NormalizedPoint::new(0.5, 0.4).unwrap()).unwrap();
            let event = InteractivePointerEvent::new("tap", sequence, vec![contact]).unwrap();
            connection.perform_interactive_pointer(event).await.unwrap();
        }
        let front = connection.reconcile_application_context().await.unwrap().surface;
        let app = ApplicationSurface::Application("com.example.app".into());
        assert_eq!(front, if stays { ApplicationSurface::Home } else { app });
    }
}

#[tokio::test]
async fn the_same_device_observation_channels_wake_only_their_own_app() {
    use trail_device::{
        ApplicationInventoryChangeObserving, DeviceLocationChangeObserving, RegionalSettingsChangeObserving,
        RuntimePermissionChangeObserving, ScreenContentChangeObserving, SystemSettingsChangeObserving,
    };
    let session = |events| {
        connection::Connection::new(
            "com.example.app".into(),
            Arc::new(Control { metro: false, engine: Arc::default(), ended: CancellationToken::new() }),
            events,
            1,
            Arc::new(FakeRuntimeClock::new(1)),
            Arc::new(trail_screen_recording::UnavailableScreenVideoSoundFiles),
        )
    };
    let activity = Arc::new(SimulationEvents::default());
    let first = session(activity.clone());
    let other = session(Arc::default());
    let mut screen = first.screen_content_changes().await.unwrap();
    let mut sibling_screen = other.screen_content_changes().await.unwrap();
    let mut inventory = first.application_inventory_changes().await.unwrap();
    let mut permission = first.runtime_permission_changes().await.unwrap();
    let mut region = first.regional_settings_changes().await.unwrap();
    let mut location = first.device_location_changes().await.unwrap();
    let mut settings = first.system_settings_changes().await.unwrap();
    let mut sibling = other.regional_settings_changes().await.unwrap();
    activity.activity(true);
    assert_eq!(inventory.try_next(), Some(()));
    assert_eq!(screen.try_next(), Some(()));
    activity.input();
    assert_eq!(screen.try_next(), Some(()));
    assert_eq!(sibling_screen.try_next(), None);
    assert_eq!(permission.try_next(), Some(()));
    assert_eq!(region.try_next(), None);
    activity.regional.notify_all();
    assert_eq!(region.try_next(), Some(()));
    assert_eq!(sibling.try_next(), None);
    assert_eq!(location.try_next(), None);
    activity.location.notify_all();
    assert_eq!(location.try_next(), Some(()));
    assert_eq!(settings.try_next(), None);
    activity.accessibility.notify_all();
    assert_eq!(settings.try_next(), Some(()));
}

#[tokio::test]
async fn a_closed_video_channel_rejoins_without_retiring_the_app_or_replaying_input() {
    use crate::hub::{Consumer, Hub};
    use trail_stream::{ScreenStreamChunkKind as Kind, ScreenStreamEvent};

    for (losses, invalid, attempts) in [(1, false, 2), (9, false, 5), (0, true, 1)] {
        let (engine, _) = host();
        engine.video_disconnects.store(losses, Ordering::SeqCst);
        engine.bad_video.store(invalid, Ordering::SeqCst);
        let ended = CancellationToken::new();
        let control = Arc::new(Control { metro: false, engine: engine.clone(), ended: ended.clone() });
        let clock = Arc::new(FakeRuntimeClock::new(1));
        let hub = Hub::new(Default::default());
        let sub =
            hub.subscribe(Consumer::Mirror, control, ended.child_token(), clock.clone(), Arc::default()).await.unwrap();
        let read = || tokio::time::timeout(std::time::Duration::from_secs(2), sub.next());
        if losses == 1 {
            for (seq, kind) in [(1, Kind::Configuration), (2, Kind::Keyframe)] {
                let Some(ScreenStreamEvent::Chunk(chunk)) = read().await.unwrap().unwrap() else { panic!("frame") };
                assert_eq!((chunk.kind, chunk.sequence), (kind, seq));
            }
            assert_eq!(engine.video_count.load(Ordering::SeqCst), attempts);
            clock.advance_to(6_000_000_000);
            engine.next_picture.notify_one();
            let Some(ScreenStreamEvent::Chunk(delta)) = read().await.unwrap().unwrap() else { panic!("delta") };
            engine.video_disconnects.store(1, Ordering::SeqCst);
            engine.next_picture.notify_one();
            let Some(ScreenStreamEvent::Chunk(fresh)) = read().await.unwrap().unwrap() else {
                panic!("new configuration")
            };
            assert_eq!((fresh.kind, fresh.sequence), (Kind::Configuration, 4));
            assert_ne!(fresh.epoch, delta.epoch);
            assert_eq!(engine.video_count.load(Ordering::SeqCst), attempts + 1);
        } else {
            if !invalid {
                // At once, then after 250 ms, 500 ms and 1 s.
                for deadline in [250_000_001, 750_000_001, 1_750_000_001] {
                    clock.advance_to_sleep_until(deadline).await;
                }
            }
            let error = read().await.unwrap().unwrap_err().error;
            assert_eq!(
                (error.detail_value("reason"), error.code == trail_base::TrailErrorCode::SessionStale),
                (Some(if invalid { "video_header" } else { "instance_video_interrupted" }), false)
            );
            assert_eq!(error.retryable, !invalid);
            assert_eq!(engine.video_count.load(Ordering::SeqCst), attempts);
        }
        assert!(!ended.is_cancelled());
        sub.cancel();
        hub.stop().await;
        assert!(!engine.video_open.load(Ordering::SeqCst));
    }
}

#[tokio::test]
async fn a_still_screen_survives_any_number_of_losses_far_apart_but_not_a_burst() {
    use crate::hub::{Consumer, Hub};
    use trail_stream::{ScreenStreamChunkKind as Kind, ScreenStreamEvent};

    let (engine, _) = host();
    let ended = CancellationToken::new();
    let control = Arc::new(Control { metro: false, engine: engine.clone(), ended: ended.clone() });
    let clock = Arc::new(FakeRuntimeClock::new(1));
    let hub = Hub::new(Default::default());
    let sub =
        hub.subscribe(Consumer::Mirror, control, ended.child_token(), clock.clone(), Arc::default()).await.unwrap();
    let read = || tokio::time::timeout(std::time::Duration::from_secs(2), sub.next());
    // Each channel sends its first picture and nothing else, as a screen where nothing moves.
    for channel in 1..=8 {
        for kind in [Kind::Configuration, Kind::Keyframe] {
            let Some(ScreenStreamEvent::Chunk(chunk)) = read().await.unwrap().unwrap() else { panic!("picture") };
            assert_eq!(chunk.kind, kind, "{channel}");
        }
        assert_eq!(engine.video_count.load(Ordering::SeqCst), channel);
        clock.advance_by(6_000_000_000);
        // The last one is lost with every channel after it.
        engine.video_disconnects.store(if channel == 8 { 9 } else { 1 }, Ordering::SeqCst);
        engine.next_picture.notify_one();
    }
    let now = trail_base::RuntimeClock::now(clock.as_ref());
    for deadline in [250_000_000, 750_000_000, 1_750_000_000] {
        clock.advance_to_sleep_until(now + deadline).await;
    }
    let error = read().await.unwrap().unwrap_err().error;
    assert_eq!(error.detail_value("reason"), Some("instance_video_interrupted"));
    sub.cancel();
    hub.stop().await;
}
