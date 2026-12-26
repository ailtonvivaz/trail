use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use async_trait::async_trait;
use tempfile::TempDir;
use tokio::sync::Semaphore;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode, TrailResult};
use trail_daemon_services::{DaemonDeviceFrameStore, DeviceFrameSession};
use trail_runtime::{
    DeviceFrameCornerRadii, DeviceFrameLayer, DeviceFrameLayerRole, DeviceFrameSnapshot, PlatformDeviceFrame,
    PlatformDeviceFrameFields, ScreenGeometry, ScreenPixelSize, ScreenRect,
};

fn frame() -> PlatformDeviceFrame {
    let frame_size = ScreenPixelSize::new(240, 480).unwrap();
    let frame_rect = ScreenRect::new(0.0, 0.0, 240.0, 480.0).unwrap();
    let layer = DeviceFrameLayer::new(
        DeviceFrameLayerRole::ShellUnderlay,
        None,
        frame_size,
        None,
        frame_rect,
        "image/png",
        vec![1, 2, 3],
    )
    .unwrap();
    let screen_geometry = ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 100.0, 200.0).unwrap(),
        Some(ScreenPixelSize::new(200, 400).unwrap()),
        2.0,
        None,
        None,
        None,
    )
    .unwrap();
    PlatformDeviceFrame::new(PlatformDeviceFrameFields {
        screen_geometry,
        frame_size,
        display_rect: ScreenRect::new(20.0, 40.0, 200.0, 400.0).unwrap(),
        corner_radii: DeviceFrameCornerRadii::new(8.0, 8.0, 8.0, 8.0).unwrap(),
        source_revision: "frame-source-1".to_owned(),
        layers: vec![layer],
        buttons: Vec::new(),
    })
    .unwrap()
}

/// A device id that is not safe to use as a folder name.
fn device() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "../unsafe/frame:device").unwrap()
}

/// A Session whose frame resolution waits for the gate.
struct GatedSession {
    resolutions: AtomicUsize,
    gate: Semaphore,
}

impl GatedSession {
    fn new(permits: usize) -> Arc<Self> {
        Arc::new(Self { resolutions: AtomicUsize::new(0), gate: Semaphore::new(permits) })
    }
}

#[async_trait]
impl DeviceFrameSession for GatedSession {
    fn device_id(&self) -> DeviceId {
        device()
    }

    fn session_id(&self) -> String {
        "session-1".to_owned()
    }

    fn generation(&self) -> u64 {
        1
    }

    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        Ok(frame().screen_geometry)
    }

    async fn resolve_device_frame(&self) -> TrailResult<Option<DeviceFrameSnapshot>> {
        self.resolutions.fetch_add(1, Ordering::SeqCst);
        self.gate.acquire().await.unwrap().forget();
        Ok(Some(DeviceFrameSnapshot {
            device_id: device(),
            frame: frame(),
            session_id: self.session_id(),
            generation: 1,
            resolved_at_monotonic_nanoseconds: 7,
        }))
    }
}

#[tokio::test]
async fn concurrent_resolutions_coalesce_and_publish_a_path_safe_content_addressed_cache() {
    let cache = TempDir::new().unwrap();
    let store = Arc::new(DaemonDeviceFrameStore::new(cache.path()));
    let session = GatedSession::new(0);
    let resolve = |store: &Arc<DaemonDeviceFrameStore>, session: &Arc<GatedSession>| {
        let (store, session) = (store.clone(), session.clone());
        tokio::spawn(async move { store.resolve(session).await })
    };
    let first = resolve(&store, &session);
    let second = resolve(&store, &session);
    while session.resolutions.load(Ordering::SeqCst) < 1 {
        tokio::task::yield_now().await;
    }
    for _ in 0..50 {
        tokio::task::yield_now().await;
    }
    session.gate.add_permits(2);

    let first = first.await.unwrap().unwrap();
    let second = second.await.unwrap().unwrap();

    assert_eq!(first, second);
    assert_eq!(session.resolutions.load(Ordering::SeqCst), 1);
    let manifest = first.manifest;
    let folders: Vec<_> = std::fs::read_dir(cache.path()).unwrap().map(|entry| entry.unwrap().path()).collect();
    assert_eq!(folders.len(), 1);
    let name = folders[0].file_name().unwrap().to_str().unwrap();
    assert!(name.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_'), "{name}");
    let revision = folders[0].join(&manifest.revision);
    let layer = &manifest.layers[0];
    let asset = revision.join("assets").join(&layer.sha256);
    assert!(revision.join("manifest.json").exists());
    assert!(asset.exists());
    assert_eq!(store.read_asset(&device(), &manifest.revision, &layer.sha256).unwrap().data, [1, 2, 3]);

    std::fs::write(&asset, [3, 2, 1]).unwrap();
    let error = store.read_asset(&device(), &manifest.revision, &layer.sha256).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
}

#[test]
fn an_asset_lookup_validates_identities_and_only_reads_the_cache() {
    let cache = TempDir::new().unwrap();
    let store = DaemonDeviceFrameStore::new(cache.path());
    let digest = "a".repeat(64);

    let path_like = store.read_asset(&device(), "../../outside", &digest).unwrap_err();
    assert_eq!(path_like.code, TrailErrorCode::InvalidArgument);
    let miss = store.read_asset(&device(), &digest, &digest).unwrap_err();
    assert_eq!(miss.code, TrailErrorCode::CapabilityUnavailable);
}

#[test]
fn a_shell_resolves_without_a_session_and_serves_its_layers() {
    let cache = TempDir::new().unwrap();
    let store = DaemonDeviceFrameStore::new(cache.path());
    let frame = frame();

    let resolution = store.publish_shell(&frame, &device(), 9).unwrap();

    assert_eq!(resolution.session_id, None);
    assert_eq!(resolution.generation, None);
    assert_eq!(resolution.manifest.screen_geometry, frame.screen_geometry);
    let layer = &resolution.manifest.layers[0];
    let asset = store.read_asset(&device(), &resolution.manifest.revision, &layer.sha256).unwrap();
    assert_eq!(asset.data, frame.layers[0].data);
}
