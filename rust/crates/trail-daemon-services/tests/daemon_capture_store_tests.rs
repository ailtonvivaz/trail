use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use tempfile::TempDir;
use trail_base::{ChangeSignal, ContinuousRuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    DaemonCaptureApplication, DaemonCaptureDevice, DaemonCaptureExport, DaemonCaptureExportJob,
    DaemonCaptureExportOptions, DaemonCaptureExportPhase, DaemonCaptureExportStatus, DaemonCaptureExports,
    DaemonCaptureFormat, DaemonCaptureId, DaemonCaptureImage, DaemonCaptureInterruption, DaemonCaptureKind,
    DaemonCaptureManifest, DaemonCapturePhase, DaemonCaptureStatus, DaemonCaptureStore, DaemonCaptureVideo,
    DaemonCaptureWriter, DaemonVideoCodec,
};
use trail_runtime::{DeviceFrameLayerRole, ScreenPixelSize, ScreenVideoSegment};

fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Tests/Fixtures/trailcapture")
}

fn at(milliseconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_millis(milliseconds)
}

fn manifest_of(id: &str, kind: DaemonCaptureKind) -> DaemonCaptureManifest {
    DaemonCaptureManifest {
        format_version: DaemonCaptureFormat::CURRENT,
        writer: DaemonCaptureWriter { name: "Trail".to_owned(), version: "0.1.0".to_owned(), build: None },
        id: id.to_owned(),
        kind,
        title: None,
        created_at: at(1_800_000_000_482),
        device: DaemonCaptureDevice {
            id: None,
            platform: "ios".to_owned(),
            kind: "simulator".to_owned(),
            name: Some("iPhone 17 Pro".to_owned()),
            os: Some("iOS 27.0".to_owned()),
            foldable: false,
            hardware_model: None,
        },
        app: None,
        screen: None,
        image: (kind == DaemonCaptureKind::Image).then(|| DaemonCaptureImage {
            page_stop: None,
            page_count: None,
            viewport_height: None,
            fixed_top_height: None,
            fixed_bottom_height: None,
            file: "screen.png".to_owned(),
        }),
        video: None,
        fold: None,
        view: None,
        frame: None,
        preview: None,
    }
}

fn manifest(id: &str) -> DaemonCaptureManifest {
    manifest_of(id, DaemonCaptureKind::Image)
}

#[test]
fn full_page_edges_are_optional_in_saved_images() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/122
    let mut image: DaemonCaptureImage = serde_json::from_str(r#"{"file":"screen.png"}"#).unwrap();
    assert_eq!(image.viewport_height, None);
    assert_eq!(serde_json::to_value(&image).unwrap(), serde_json::json!({"file":"screen.png"}));
    image.page_count = Some(3);
    image.page_stop = Some("timeout".to_owned());
    image.viewport_height = Some(800);
    image.fixed_top_height = Some(100);
    let saved = serde_json::to_value(&image).unwrap();
    assert_eq!(saved["viewportHeight"], 800);
    assert_eq!(saved["fixedTopHeight"], 100);
    assert!(saved.get("fixedBottomHeight").is_none());
    assert_eq!(serde_json::from_value::<DaemonCaptureImage>(saved).unwrap(), image);
}

fn new_id() -> String {
    DaemonCaptureId::make(SystemTime::now())
}

/// Writes `manifest` straight into `package`, past the checks of the store.
fn place(manifest: &DaemonCaptureManifest, package: &Path) {
    std::fs::create_dir_all(package).unwrap();
    let data = serde_json::to_vec(manifest).unwrap();
    std::fs::write(package.join(DaemonCaptureFormat::MANIFEST_FILENAME), data).unwrap();
}

fn refused<T: std::fmt::Debug>(result: TrailResult<T>, code: TrailErrorCode) -> TrailError {
    let error = result.unwrap_err();
    assert_eq!(error.code, code, "{error:?}");
    error
}

fn gallery(root: &TempDir) -> DaemonCaptureStore {
    DaemonCaptureStore::new(root.path().join("captures"), root.path().join("exports"))
}

#[test]
fn every_published_version_stays_readable() {
    let package = fixtures().join("v1/image.trailcapture");

    let manifest = DaemonCaptureStore::read(&package).unwrap();

    assert_eq!(manifest.format_version, 1);
    assert_eq!(manifest.kind, DaemonCaptureKind::Image);
    assert_eq!(manifest.device.name.as_deref(), Some("iPhone 17 Pro"));
    assert_eq!(manifest.app.as_ref().and_then(|app| app.name.as_deref()), Some("Trail Sample"));
    assert_eq!(manifest.image.as_ref().map(|image| image.file.as_str()), Some("screen.png"));
    assert_eq!(manifest.preview.as_ref().map(|preview| preview.look.as_str()), Some("framed2D"));
    assert_eq!(manifest.display_name(), "Trail Sample – iPhone 17 Pro");
    let art = DaemonCaptureStore::frame_art(&manifest, &package).unwrap();
    let roles: Vec<_> = art.layers.iter().map(|layer| layer.role).collect();
    assert_eq!(roles, [DeviceFrameLayerRole::ShellUnderlay]);
    assert_eq!(art.frame_size, ScreenPixelSize::new(6, 10).unwrap());
}

#[test]
fn an_additive_change_keeps_the_version() {
    let package = fixtures().join("v1/additive.trailcapture");

    let manifest = DaemonCaptureStore::read(&package).unwrap();

    assert_eq!(manifest.preview.as_ref().map(|preview| preview.look.as_str()), Some("someLookFromTheFuture"));
    let art = DaemonCaptureStore::frame_art(&manifest, &package).unwrap();
    let roles: Vec<_> = art.layers.iter().map(|layer| layer.role).collect();
    assert_eq!(roles, [DeviceFrameLayerRole::ShellUnderlay]);
}

#[test]
fn a_package_from_a_newer_format_is_refused_with_the_trail_that_wrote_it() {
    let root = TempDir::new().unwrap();
    let package = root.path().join("newer.trailcapture");
    std::fs::create_dir_all(&package).unwrap();
    let newer = br#"{"formatVersion": 99, "writer": {"name": "Trail", "version": "9.0.0"}, "somethingNew": true}"#;
    std::fs::write(package.join(DaemonCaptureFormat::MANIFEST_FILENAME), newer).unwrap();

    let error = refused(DaemonCaptureStore::read(&package), TrailErrorCode::UnsupportedCaptureFormat);

    assert!(error.message.contains("Trail 9.0.0"));
    assert!(error.details.iter().any(|detail| detail.key == "formatVersion" && detail.value == "99"));
}

#[test]
fn a_package_whose_id_is_not_a_ulid_is_refused() {
    let root = TempDir::new().unwrap();
    let package = root.path().join("forged.trailcapture");
    place(&manifest("../../escape"), &package);

    refused(DaemonCaptureStore::read(&package), TrailErrorCode::InvalidArgument);
    let store = DaemonCaptureStore::new(root.path(), root.path());
    assert!(store.make_export_folder("../../escape", uuid::Uuid::new_v4()).is_err());
}

#[cfg(unix)]
#[test]
fn a_package_naming_a_file_outside_itself_is_refused() {
    let root = TempDir::new().unwrap();
    let outside = root.path().join("secret.png");
    std::fs::write(&outside, b"secret").unwrap();
    for (index, file) in ["../secret.png", outside.to_str().unwrap(), "linked.png"].into_iter().enumerate() {
        let package = root.path().join(format!("case{index}.trailcapture"));
        std::fs::create_dir_all(&package).unwrap();
        std::os::unix::fs::symlink(&outside, package.join("linked.png")).unwrap();
        let mut manifest = manifest(&new_id());
        manifest.image.as_mut().unwrap().file = file.to_owned();
        place(&manifest, &package);

        refused(DaemonCaptureStore::read(&package), TrailErrorCode::InvalidArgument);
    }
}

#[test]
fn a_video_leaves_in_the_codec_asked_for_or_in_one_this_host_writes() {
    let mut recording = manifest(&new_id());
    let mut video = DaemonCaptureVideo::new("timeline.jsonl");
    video.segments = vec![ScreenVideoSegment {
        panel: "panel-0".to_owned(),
        file: "video/panel-0/0001.mp4".to_owned(),
        pixel_size: ScreenPixelSize::new(1179, 2556).unwrap(),
        codec: "h264".to_owned(),
        start_nanoseconds: 0,
        frames: 1,
        skipped_frames: 0,
        byte_count: 1,
    }];
    recording.video = Some(video);
    let picked = DaemonCaptureExportOptions::default();
    let h264 = DaemonCaptureExportOptions { codec: Some(DaemonVideoCodec::H264), ..picked };
    let encoded = if cfg!(target_os = "macos") { DaemonVideoCodec::Hevc } else { DaemonVideoCodec::H264 };
    assert_eq!([picked, h264].map(|it| it.video_codec(&recording)), [encoded, DaemonVideoCodec::H264]);

    recording.video.as_mut().unwrap().segments[0].codec = "hevc".to_owned();
    assert_eq!([picked, h264].map(|it| it.video_codec(&recording)), [DaemonVideoCodec::Hevc, DaemonVideoCodec::H264]);
}

#[test]
fn a_device_without_a_frame_is_exported_alone_and_a_foldable_still_asks_for_its_model() {
    let framed = DaemonCaptureExportOptions::default();
    let phone = manifest(&new_id());
    assert_eq!(framed.for_capture(&phone), DaemonCaptureExportOptions { framed: false, ..framed });

    let mut foldable = phone;
    foldable.device.foldable = true;
    assert_eq!(framed.for_capture(&foldable), framed);
}

#[cfg(unix)]
#[test]
fn a_package_holding_a_symlink_is_refused_even_one_no_manifest_field_names() {
    let root = TempDir::new().unwrap();
    let package = root.path().join("linked.trailcapture");
    place(&manifest(&new_id()), &package);
    std::os::unix::fs::symlink(root.path(), package.join("QuickLook")).unwrap();

    refused(DaemonCaptureStore::read(&package), TrailErrorCode::InvalidArgument);
}

#[test]
fn the_gallery_keeps_one_ulid_named_package_per_capture_and_exports_outside_it() {
    let root = TempDir::new().unwrap();
    let store = gallery(&root);
    let (older, _) = store.make_package(at(1_800_000_000_000)).unwrap();
    let (newer, folder) = store.make_package(at(1_800_000_001_000)).unwrap();
    assert_eq!(folder.file_name().unwrap().to_str(), Some(format!("{newer}.trailcapture").as_str()));
    for id in [&older, &newer] {
        store.write(&manifest(id)).unwrap();
    }
    let written = std::fs::read_to_string(folder.join("manifest.json")).unwrap();
    assert!(written.contains("\"formatVersion\" : 1"));
    assert!(written.contains("08:00:00.482Z"));
    let listed = |store: &DaemonCaptureStore| -> Vec<String> {
        store.manifests().into_iter().map(|manifest| manifest.id).collect()
    };
    assert_eq!(listed(&store), [newer.clone(), older.clone()]);

    let export = store.make_export_folder(&newer, uuid::Uuid::new_v4()).unwrap();
    assert!(!export.starts_with(&folder));
    store.delete(&newer).unwrap();
    assert!(!folder.exists());
    assert!(!export.exists());
    assert_eq!(listed(&store), [older]);
}

#[test]
fn a_gallery_folder_cannot_stand_in_for_a_different_capture_id() {
    let root = TempDir::new().unwrap();
    let store = gallery(&root);
    let (id, folder) = store.make_package(SystemTime::now()).unwrap();
    let other = manifest(&new_id());
    place(&other, &folder);

    refused(store.manifest(&id), TrailErrorCode::InvalidArgument);
    assert!(store.manifests().is_empty());
    // A standalone package can be named freely.
    assert_eq!(DaemonCaptureStore::read(&folder).unwrap().id, other.id);
}

#[cfg(unix)]
#[test]
fn a_gallery_entry_must_be_the_package_itself() {
    let root = TempDir::new().unwrap();
    let store = gallery(&root);
    let (id, folder) = store.make_package(SystemTime::now()).unwrap();
    store.write(&manifest(&id)).unwrap();
    let external = root.path().join("copy.trailcapture");
    std::fs::rename(&folder, &external).unwrap();
    std::os::unix::fs::symlink(&external, &folder).unwrap();

    refused(store.manifest(&id), TrailErrorCode::InvalidArgument);
    assert!(store.manifests().is_empty());
}

/// A gallery with one Capture and its export history.
struct Exporting {
    root: TempDir,
    store: DaemonCaptureStore,
    folder: PathBuf,
    capture: DaemonCaptureStatus,
    history: DaemonCaptureExports,
}

fn history(store: &DaemonCaptureStore) -> DaemonCaptureExports {
    DaemonCaptureExports::new(store.clone(), ChangeSignal::new(), Arc::new(ContinuousRuntimeClock))
}

impl Exporting {
    fn new(kind: DaemonCaptureKind) -> Self {
        let root = TempDir::new().unwrap();
        let store = gallery(&root);
        let (id, folder) = store.make_package(SystemTime::now()).unwrap();
        let capture = DaemonCaptureStatus::resting(manifest_of(&id, kind), &folder);
        let history = history(&store);
        Self { root, store, folder, capture, history }
    }

    fn begin(&mut self, export_id: Option<&str>) -> TrailResult<Arc<DaemonCaptureExportJob>> {
        self.history.begin(&self.capture, export_id)
    }

    fn reopened(&self) -> DaemonCaptureExports {
        history(&self.store)
    }

    fn receipts(&self, history: &DaemonCaptureExports) -> Option<Vec<DaemonCaptureExportStatus>> {
        history.including_exports(&self.capture).exports
    }

    fn result(&self, job: &DaemonCaptureExportJob, file: &Path) -> DaemonCaptureExport {
        DaemonCaptureExport {
            capture_id: self.capture.manifest.id.clone(),
            kind: self.capture.manifest.kind,
            file: file.to_path_buf(),
            width: 1,
            height: 1,
            byte_count: 1,
            codec: None,
            duration_nanoseconds: None,
            frames: None,
            captions: false,
            export_id: Some(job.export_id.clone()),
        }
    }
}

fn written(job: &DaemonCaptureExportJob, name: &str) -> PathBuf {
    let file = job.folder.join(name);
    std::fs::write(&file, [42]).unwrap();
    file
}

fn assert_duplicate(result: TrailResult<Arc<DaemonCaptureExportJob>>, attempted: &str) {
    let error = result.err().unwrap();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument, "{attempted}: {error:?}");
    assert!(error.message.contains("export"), "{error:?}");
}

#[test]
fn a_different_file_at_the_export_path_never_becomes_the_result_of_an_earlier_render() {
    let mut fixture = Exporting::new(DaemonCaptureKind::Image);
    let job = fixture.begin(None).unwrap();
    let file = written(&job, "Example.png");
    let result = fixture.result(&job, &file);
    fixture.history.finish(&job, Some(result), false).unwrap();
    std::fs::rename(&file, fixture.root.path().join("original.png")).unwrap();
    std::fs::write(&file, [24]).unwrap();

    let receipt = fixture.receipts(&fixture.reopened()).unwrap().remove(0);

    assert_eq!(receipt.phase, DaemonCaptureExportPhase::Unavailable);
    assert_eq!(receipt.result, None);
    assert_eq!(receipt.progress, None);
}

#[test]
fn a_render_whose_file_cannot_be_confirmed_ends_with_a_failed_receipt() {
    let mut fixture = Exporting::new(DaemonCaptureKind::Image);
    let job = fixture.begin(None).unwrap();
    let missing = fixture.result(&job, &job.folder.join("Example.png"));

    refused(fixture.history.finish(&job, Some(missing), false), TrailErrorCode::Internal);

    assert!(!fixture.history.is_exporting(&fixture.capture.manifest.id));
    let receipt = fixture.receipts(&fixture.reopened()).unwrap().remove(0);
    assert_eq!(receipt.export_id, job.export_id);
    assert_eq!(receipt.phase, DaemonCaptureExportPhase::Failed);
    assert_eq!(receipt.result, None);
}

#[test]
fn a_replacement_package_at_the_original_path_cannot_inherit_an_active_export() {
    let mut fixture = Exporting::new(DaemonCaptureKind::Image);
    let job = fixture.begin(None).unwrap();
    let file = written(&job, "Example.png");
    let result = fixture.result(&job, &file);
    std::fs::rename(&fixture.folder, fixture.root.path().join("original.trailcapture")).unwrap();
    std::fs::create_dir(&fixture.folder).unwrap();

    assert_eq!(fixture.receipts(&fixture.history), None);
    refused(fixture.history.finish(&job, Some(result), false), TrailErrorCode::Internal);
    assert!(!fixture.history.is_exporting(&fixture.capture.manifest.id));
    assert_eq!(fixture.receipts(&fixture.reopened()), None);
}

#[test]
fn an_export_survives_a_lost_reply_and_belongs_to_its_original_package() {
    let mut fixture = Exporting::new(DaemonCaptureKind::Image);
    let root = fixture.root.path().to_path_buf();
    let copy = root.join("copy.trailcapture");
    let export_id = uuid::Uuid::new_v4().to_string().to_uppercase();
    let job = fixture.begin(Some(&export_id)).unwrap();
    let file = written(&job, "Example.png");
    let result = fixture.result(&job, &file);
    fixture.history.finish(&job, Some(result.clone()), false).unwrap();

    let reopened = fixture.reopened();
    let receipt = fixture.receipts(&reopened).unwrap().remove(0);
    assert_eq!(receipt.phase, DaemonCaptureExportPhase::Completed);
    assert_eq!(receipt.result, Some(result));
    std::fs::rename(&fixture.folder, &copy).unwrap();
    let moved = DaemonCaptureStatus::resting(fixture.capture.manifest.clone(), &copy);
    assert_eq!(reopened.including_exports(&moved).exports, None);
    std::fs::create_dir(&fixture.folder).unwrap();
    assert_eq!(fixture.receipts(&reopened), None);
    std::fs::rename(&fixture.folder, root.join("replacement.trailcapture")).unwrap();
    std::fs::rename(&copy, &fixture.folder).unwrap();
    std::fs::rename(&job.folder, root.join("moved")).unwrap();
    let unavailable = fixture.receipts(&reopened).unwrap().remove(0);
    assert_eq!(unavailable.phase, DaemonCaptureExportPhase::Unavailable);
    assert_eq!(unavailable.result, None);
    let lowercased = export_id.to_lowercase();
    assert_duplicate(fixture.begin(Some(&lowercased)), "another case of the same id");
}

#[test]
fn an_interrupted_export_is_terminal_even_if_its_writer_later_returns_a_file() {
    let mut fixture = Exporting::new(DaemonCaptureKind::Video);
    let job = fixture.begin(None).unwrap();
    job.report(0.80);
    fixture.history.finish(&job, None, true).unwrap();
    let file = written(&job, "Example.mp4");
    let late = fixture.result(&job, &file);

    assert!(fixture.history.finish(&job, Some(late), false).is_err());

    assert!(!fixture.history.is_exporting(&fixture.capture.manifest.id));
    let receipt = fixture.receipts(&fixture.reopened()).unwrap().remove(0);
    assert_eq!(receipt.phase, DaemonCaptureExportPhase::Interrupted);
    assert_eq!(receipt.result, None);
}

#[test]
fn progress_is_monotonic_a_pending_file_never_counts_and_an_export_id_is_reserved_once() {
    let mut fixture = Exporting::new(DaemonCaptureKind::Video);
    let job = fixture.begin(None).unwrap();
    let progress = |fixture: &Exporting| fixture.receipts(&fixture.history).unwrap()[0].progress;
    job.report(0.62);
    job.report(0.10);
    assert_eq!(progress(&fixture), Some(62));
    job.report(1.0);
    assert_eq!(progress(&fixture), Some(99));
    assert_duplicate(fixture.begin(Some(&job.export_id)), "a live export");

    std::fs::write(job.folder.join("partial.mp4"), [1]).unwrap();
    let interrupted = fixture.receipts(&fixture.reopened()).unwrap().remove(0);
    assert_eq!(interrupted.phase, DaemonCaptureExportPhase::Interrupted);
    assert_eq!(interrupted.result, None);
    fixture.history.finish(&job, None, false).unwrap();
    assert_eq!(fixture.receipts(&fixture.history).unwrap()[0].phase, DaemonCaptureExportPhase::Failed);
}

#[test]
fn finishing_other_attempts_neither_evicts_a_live_export_nor_frees_an_older_export_id() {
    let mut fixture = Exporting::new(DaemonCaptureKind::Image);
    let live = fixture.begin(None).unwrap();
    let mut finished = Vec::new();
    for _ in 0..=DaemonCaptureExports::RECENT_LIMIT {
        let job = fixture.begin(None).unwrap();
        fixture.history.finish(&job, None, false).unwrap();
        finished.push(job.export_id.clone());
    }

    let receipts = fixture.receipts(&fixture.history).unwrap();

    let in_phase = |phase| -> Vec<String> {
        receipts.iter().filter(|receipt| receipt.phase == phase).map(|receipt| receipt.export_id.clone()).collect()
    };
    assert_eq!(in_phase(DaemonCaptureExportPhase::Rendering), std::slice::from_ref(&live.export_id));
    let kept: Vec<String> = finished.iter().skip(1).rev().cloned().collect();
    assert_eq!(in_phase(DaemonCaptureExportPhase::Failed), kept);
    assert_duplicate(fixture.begin(Some(&finished[0])), "an evicted id");
}

#[test]
fn ids_are_ulids_of_26_characters_sorting_by_time_and_never_a_path() {
    let first = DaemonCaptureId::make(at(1_800_000_000_000));
    let second = DaemonCaptureId::make(at(1_800_000_000_002));

    assert_eq!(first.len(), 26);
    assert!(first < second);
    assert!(DaemonCaptureId::is_valid(&first));
    assert!(!DaemonCaptureId::is_valid(&format!("../{}", &first[3..])));
    assert!(!DaemonCaptureId::is_valid(&first.to_lowercase()));
}

#[test]
fn a_video_with_no_end_at_rest_is_interrupted() {
    let mut manifest = manifest_of(&new_id(), DaemonCaptureKind::Video);
    manifest.video = Some(DaemonCaptureVideo::new("video/timeline.jsonl"));
    let phase = |manifest: &DaemonCaptureManifest| DaemonCaptureStatus::resting(manifest.clone(), "/tmp").phase;
    assert_eq!(phase(&manifest), DaemonCapturePhase::Interrupted);

    manifest.video.as_mut().unwrap().ended_at = Some(SystemTime::now());

    assert_eq!(phase(&manifest), DaemonCapturePhase::Ready);
}

#[test]
fn what_a_video_lost_is_written_in_its_manifest_and_one_that_lost_nothing_has_no_such_field() {
    let root = TempDir::new().unwrap();
    let store = gallery(&root);
    let (id, folder) = store.make_package(at(1_800_000_000_000)).unwrap();
    let mut manifest = manifest_of(&id, DaemonCaptureKind::Video);
    manifest.video = Some(DaemonCaptureVideo::new("video/timeline.jsonl"));
    store.write(&manifest).unwrap();
    let file = folder.join("manifest.json");
    assert!(!std::fs::read_to_string(&file).unwrap().contains("interruptions"));
    assert_eq!(store.manifest(&id).unwrap().unwrap().video, manifest.video);

    manifest.video.as_mut().unwrap().interruptions = Some(vec![
        DaemonCaptureInterruption {
            start_nanoseconds: 2_000_000_000,
            duration_nanoseconds: Some(3_200_000_000),
            code: "runner_unavailable".to_owned(),
        },
        DaemonCaptureInterruption {
            start_nanoseconds: 10_000_000_000,
            duration_nanoseconds: None,
            code: "from_a_newer_trail".to_owned(),
        },
    ]);
    store.write(&manifest).unwrap();

    assert_eq!(store.manifest(&id).unwrap().unwrap().video, manifest.video);
}

#[test]
fn the_name_a_copy_takes_is_the_title_else_app_and_device_never_a_date_nor_a_path() {
    let mut manifest = manifest(&new_id());
    assert_eq!(manifest.display_name(), "iPhone 17 Pro");
    manifest.app = Some(DaemonCaptureApplication {
        id: "com.example.app".to_owned(),
        name: Some("Example App".to_owned()),
        version: None,
        build: None,
    });
    assert_eq!(manifest.display_name(), "Example App – iPhone 17 Pro");
    manifest.title = Some("Sign-in a/b: ok".to_owned());
    assert_eq!(manifest.display_name(), "Sign-in a-b- ok");
}
