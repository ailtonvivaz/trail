use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use tempfile::TempDir;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    DaemonDeviceModelFile, DaemonDeviceModelFormat, DaemonDeviceModelKind, DaemonDeviceModelSource,
    DaemonDeviceModelStore, DeviceModelSession,
};
use trail_device::{DeviceFoldState, DevicePose};
use trail_runtime::DevicePosture;

const CHUNK: i64 = DaemonDeviceModelStore::MAXIMUM_CHUNK_BYTES as i64;

struct Source {
    path: Option<PathBuf>,
    calls: AtomicUsize,
}

#[async_trait]
impl DaemonDeviceModelSource for Source {
    async fn model_file(&self, _: &DeviceId, _: Option<&str>, _: &DeviceFoldState) -> Option<DaemonDeviceModelFile> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Some(DaemonDeviceModelFile {
            path: self.path.clone()?,
            kind: DaemonDeviceModelKind::Foldable3d,
            format: DaemonDeviceModelFormat::Usdz,
            source_description: "xcode-17A1:SharedFrameworks/Fake/V68.usdz".to_owned(),
            variants: vec!["Dark".to_owned(), "Light".to_owned()],
        })
    }
}

fn device() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "model-fixture").unwrap()
}

/// A device with a hinge, or one whose fold capability says it has none.
struct Session {
    foldable: bool,
}

#[async_trait]
impl DeviceModelSession for Session {
    fn device_id(&self) -> DeviceId {
        device()
    }

    async fn fold_state(&self) -> TrailResult<DeviceFoldState> {
        if !self.foldable {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This device has a single display and no hinge.",
            ));
        }
        DeviceFoldState::new(DevicePosture::Unfolded, Some(180.0), 1, 2, None, DevicePose::ALL)
    }
}

struct Fixture {
    directory: TempDir,
    contents: Vec<u8>,
    source: Arc<Source>,
    store: DaemonDeviceModelStore,
}

impl Fixture {
    fn new(bytes: usize, host_has_model: bool) -> Self {
        let directory = TempDir::new().unwrap();
        let path = directory.path().join("V68.usdz");
        let contents: Vec<u8> = (0..bytes).map(|index| (index.wrapping_mul(31).wrapping_add(7)) as u8).collect();
        std::fs::write(&path, &contents).unwrap();
        let source = Arc::new(Source { path: host_has_model.then_some(path), calls: AtomicUsize::new(0) });
        let store = DaemonDeviceModelStore::new(source.clone());
        Self { directory, contents, source, store }
    }

    fn model(&self) -> PathBuf {
        self.directory.path().join("V68.usdz")
    }

    async fn resolve(&self) -> TrailResult<trail_daemon_services::DaemonDeviceModelResolution> {
        self.store.resolve(&Session { foldable: true }, None).await
    }
}

fn sha256(data: &[u8]) -> String {
    Sha256::digest(data).iter().map(|byte| format!("{byte:02x}")).collect()
}

fn has_reason(error: &TrailError, reason: &str) -> bool {
    error.details.iter().any(|detail| detail.key == "reason" && detail.value == reason)
}

fn touch_later(path: &Path) {
    let file = std::fs::File::options().write(true).open(path).unwrap();
    file.set_modified(SystemTime::now() + Duration::from_secs(120)).unwrap();
}

#[tokio::test]
async fn a_foldable_resolves_a_content_addressed_descriptor_with_no_absolute_host_path() {
    let fixture = Fixture::new(10_000, true);

    let model = fixture.resolve().await.unwrap();

    assert_eq!(model.device_id, device());
    assert_eq!(model.kind, DaemonDeviceModelKind::Foldable3d);
    assert_eq!(model.format, DaemonDeviceModelFormat::Usdz);
    assert_eq!(model.byte_count, 10_000);
    assert_eq!(model.sha256, sha256(&fixture.contents));
    assert_eq!(model.variants, ["Dark", "Light"]);
    assert!(model.source_revision.starts_with("xcode-17A1:SharedFrameworks/Fake/V68.usdz@"));
    assert!(!model.source_revision.contains(fixture.directory.path().to_str().unwrap()));
    assert!(model.source_revision.len() <= 256);
    assert_eq!(fixture.resolve().await.unwrap(), model);
}

#[tokio::test]
async fn chunks_reassemble_the_file_and_the_last_one_is_short() {
    let size = DaemonDeviceModelStore::MAXIMUM_CHUNK_BYTES as usize + 1_234;
    let fixture = Fixture::new(size, true);
    let model = fixture.resolve().await.unwrap();
    let read = |offset, length| fixture.store.read_chunk(&device(), &model.sha256, offset, length).unwrap();

    let first = read(0, CHUNK);
    let second = read(first.data.len() as i64, CHUNK);

    assert_eq!(first.data.len() as i64, CHUNK);
    assert_eq!(second.data.len(), 1_234);
    assert_eq!(second.offset, CHUNK as u64);
    assert_eq!(second.byte_count, size as u64);
    assert_eq!([first.data, second.data].concat(), fixture.contents);
    assert_eq!(read(100, 50).data, fixture.contents[100..150]);
}

#[tokio::test]
async fn chunk_requests_are_bounded_and_only_serve_the_file_resolved_for_that_digest() {
    let fixture = Fixture::new(2_048, true);
    let unresolved = fixture.store.read_chunk(&device(), &sha256(&fixture.contents), 0, 10).unwrap_err();
    assert_eq!(unresolved.code, TrailErrorCode::CapabilityUnavailable);

    let model = fixture.resolve().await.unwrap();
    let unknown = "a".repeat(64);
    let cases = [
        (unknown.as_str(), 0, 10, TrailErrorCode::CapabilityUnavailable),
        ("../../etc/passwd", 0, 10, TrailErrorCode::InvalidArgument),
        (model.sha256.as_str(), 2_048, 10, TrailErrorCode::InvalidArgument),
        (model.sha256.as_str(), -1, 10, TrailErrorCode::InvalidArgument),
        (model.sha256.as_str(), 0, 0, TrailErrorCode::InvalidArgument),
        (model.sha256.as_str(), 0, CHUNK + 1, TrailErrorCode::InvalidArgument),
    ];
    for (digest, offset, length, expected) in cases {
        let error = fixture.store.read_chunk(&device(), digest, offset, length).unwrap_err();
        assert_eq!(error.code, expected, "{digest} {offset} {length}");
    }
}

#[tokio::test]
async fn a_model_that_changed_on_disk_fails_asset_changed_until_resolved_again() {
    let fixture = Fixture::new(4_096, true);
    let model = fixture.resolve().await.unwrap();
    let replaced = vec![7u8; 4_096];
    std::fs::write(fixture.model(), &replaced).unwrap();
    touch_later(&fixture.model());
    let read = || fixture.store.read_chunk(&device(), &model.sha256, 0, 1_024).unwrap_err();

    let error = read();
    assert_eq!(error.code, TrailErrorCode::ObservationStale);
    assert!(has_reason(&error, "asset_changed"));
    // The stale digest is forgotten; resolving again describes the new file.
    assert_eq!(read().code, TrailErrorCode::CapabilityUnavailable);
    let fresh = fixture.resolve().await.unwrap();
    assert_eq!(fresh.sha256, sha256(&replaced));
    assert_ne!(fresh.sha256, model.sha256);
    assert_ne!(fresh.source_revision, model.source_revision);
}

#[tokio::test]
async fn a_device_without_a_hinge_fails_device_not_foldable_without_asking_the_host() {
    let fixture = Fixture::new(64, true);

    let error = fixture.store.resolve(&Session { foldable: false }, None).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(has_reason(&error, "device_not_foldable"));
    assert_eq!(fixture.source.calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn a_foldable_whose_model_the_host_lacks_fails_model_unavailable() {
    let lacking = Fixture::new(64, false);
    let error = lacking.resolve().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(has_reason(&error, "model_unavailable"));

    // A located file that is gone is the same answer.
    let gone = Fixture::new(64, true);
    std::fs::remove_file(gone.model()).unwrap();
    assert!(has_reason(&gone.resolve().await.unwrap_err(), "model_unavailable"));
}
