use crate::support;

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::SystemTime;

use async_trait::async_trait;
use futures_util::{StreamExt, stream};
use support::*;
use trail_android_setup::*;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{TrailErrorCode, TrailResult};
use trail_device::{
    PlatformSetupFailureClass, PlatformSetupPhase, PlatformSetupProgress, PlatformSetupProvider, PlatformSetupReason,
    PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStepKind,
};

/// Serves the zips by file name with Range support, over a fake network.
struct Wire {
    files: HashMap<String, Vec<u8>>,
    drop_after: Option<usize>,
    ranges: Mutex<Vec<Option<i64>>>,
}

#[async_trait]
impl PackageHttpTransport for Wire {
    async fn open(&self, request: PackageRequest) -> Result<PackageResponse, AndroidPackageDownloadError> {
        self.ranges.lock().unwrap().push(request.range_start);
        let name = request.url.path().rsplit('/').next().unwrap_or_default();
        let Some(data) = self.files.get(name) else {
            return Ok(PackageResponse { status_code: 404, body: stream::empty().boxed() });
        };
        let start = request.range_start.map_or(0, |start| usize::try_from(start).unwrap());
        let status_code = if request.range_start.is_some() { 206 } else { 200 };
        let end = self.drop_after.map_or(data.len(), |limit| (start + limit).min(data.len()));
        let mut pieces: Vec<Result<Vec<u8>, AndroidPackageDownloadError>> =
            data[start..end].chunks(1_000).map(|piece| Ok(piece.to_vec())).collect();
        if end < data.len() {
            pieces.push(Err(AndroidPackageDownloadError::Network { detail: "lost".to_owned() }));
        }
        Ok(PackageResponse { status_code, body: stream::iter(pieces).boxed() })
    }
}

struct Repository {
    repository: Vec<u8>,
    images: Vec<u8>,
}

#[async_trait]
impl RepositoryFetch for Repository {
    async fn fetch(&self, url: &str, _: Option<SystemTime>) -> Result<RepositoryResponse, AndroidPackageDownloadError> {
        let data = if url.ends_with("repository2-3.xml") { &self.repository } else { &self.images };
        Ok(RepositoryResponse { data: Some(data.clone()), last_modified: None })
    }
}

struct Offline;

#[async_trait]
impl SkinSource for Offline {
    async fn fetch(&self, _: reqwest::Url) -> Result<Vec<u8>, AndroidPackageDownloadError> {
        Err(AndroidPackageDownloadError::Network { detail: "offline".to_owned() })
    }
}

struct Package {
    path: &'static str,
    zip: &'static str,
    data: Vec<u8>,
    license: &'static str,
    dependencies: &'static str,
}

/// A package zip with a stored (uncompressed) payload, so it has a predictable size.
fn package(path: &'static str, zip: &'static str, top: &str, size: usize, license: &'static str) -> Package {
    let payload: Vec<u8> = (0..size).map(|i| (i * 7 + i / 251) as u8).collect();
    let mut writer = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let options = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    for (name, content) in [("source.properties", b"Pkg.Revision=37.0.1\n".as_slice()), ("payload", &payload)] {
        writer.start_file(format!("{top}/{name}"), options).unwrap();
        std::io::Write::write_all(&mut writer, content).unwrap();
    }
    let data = writer.finish().unwrap().into_inner();
    Package { path, zip, data, license, dependencies: "" }
}

fn packages() -> [Package; 3] {
    let tools = package("platform-tools", "platform-tools_r37.zip", "platform-tools", 30_000, "android-sdk-license");
    let emulator = package("emulator", "emulator-darwin_aarch64.zip", "emulator", 80_000, "android-sdk-license");
    let mut image = package(IMAGE_PACKAGE, "arm64-v8a-36.zip", "arm64-v8a", 120_000, "android-sdk-arm-dbt-license");
    image.dependencies = "<dependencies><dependency path=\"emulator\"><min-revision><major>35</major><minor>4</minor><micro>9</micro></min-revision></dependency></dependencies>";
    [tools, emulator, image]
}

fn xml(packages: &[Package], license: (&str, &str)) -> Vec<u8> {
    let body: String = packages
        .iter()
        .map(|package| {
            format!(
                "<remotePackage path=\"{}\"><revision><major>37</major><minor>0</minor><micro>1</micro></revision>\
                 <uses-license ref=\"{}\"/>{}<channelRef ref=\"channel-0\"/><archives><archive><complete>\
                 <size>{}</size><checksum type=\"sha1\">{}</checksum><url>{}</url></complete>\
                 <host-os>macosx</host-os><host-arch>aarch64</host-arch></archive></archives></remotePackage>",
                package.path,
                package.license,
                package.dependencies,
                package.data.len(),
                sha1_hex(&package.data),
                package.zip,
            )
        })
        .collect();
    format!(
        "<?xml version='1.0'?><root><license id=\"{}\" type=\"text\">{}</license>{body}</root>",
        license.0, license.1
    )
    .into_bytes()
}

struct Rig {
    fixture: SdkFixture,
    wire: Arc<Wire>,
    provider: AndroidPlatformSetupProvider,
    sizes: [i64; 3],
}

/// `corrupted` serves other bytes than the manifest announces for that package.
fn rig(corrupted: Option<&str>, drop_after: Option<usize>) -> Rig {
    rig_with_image(corrupted, drop_after, IMAGE_PACKAGE)
}

fn rig_with_image(corrupted: Option<&str>, drop_after: Option<usize>, path: &'static str) -> Rig {
    let fixture = SdkFixture::new();
    let mut packages = packages();
    packages[2].path = path;
    let sizes = [0, 1, 2].map(|index| packages[index].data.len() as i64);
    let files = packages
        .iter()
        .map(|package| {
            let mut data = package.data.clone();
            if corrupted == Some(package.path) {
                data.iter_mut().for_each(|byte| *byte ^= 0xFF);
            }
            (package.zip.to_owned(), data)
        })
        .collect();
    let wire = Arc::new(Wire { files, drop_after, ranges: Mutex::default() });
    let repository = Repository {
        repository: xml(&packages[..2], ("android-sdk-license", "SDK terms")),
        images: xml(&packages[2..], ("android-sdk-arm-dbt-license", "ARM terms")),
    };
    let cache = AndroidRepositoryManifestCache::new(
        fixture.root.path().join("cache"),
        Arc::new(repository),
        system_wall_clock(),
    );
    let sdk = fixture.sdk.clone();
    let mut parts = AndroidSetupParts::new(
        Arc::new(move || Some(sdk.clone())),
        fixture.sdk.clone(),
        fixture.avd_home.clone(),
        cache,
    );
    parts.downloader = AndroidPackageDownloader::new(wire.clone(), 4_000);
    parts.installer = AndroidPackageInstaller::new(Arc::new(ZipExtractor), Arc::new(FakeCommands::default()), HOST);
    parts.skin_fetcher = AndroidSkinFetcher::new(Arc::new(Offline));
    parts.free_disk_bytes = Arc::new(|_| Some(100 * GIGABYTE));
    parts.host = HOST;
    parts.clock = Arc::new(FakeRuntimeClock::new(0));
    Rig { fixture, wire, provider: AndroidPlatformSetupProvider::new(parts), sizes }
}

const LICENSES: [&str; 2] = ["android-sdk-license", "android-sdk-arm-dbt-license"];

fn input(component: Option<&str>) -> PlatformSetupRunInput {
    PlatformSetupRunInput {
        component: component.map(str::to_owned),
        accepted_licenses: LICENSES.map(str::to_owned).to_vec(),
        ..PlatformSetupRunInput::default()
    }
}

type Log = Arc<Mutex<Vec<PlatformSetupProgress>>>;

async fn run(
    rig: &Rig,
    step: PlatformSetupStepKind,
    input: PlatformSetupRunInput,
    log: &Log,
) -> Result<(), PlatformSetupRunFailure> {
    let log = log.clone();
    rig.provider.run(step, input, Arc::new(move |progress| log.lock().unwrap().push(progress))).await
}

fn downloading(log: &Log) -> Vec<PlatformSetupProgress> {
    log.lock().unwrap().iter().filter(|p| p.phase == PlatformSetupPhase::Downloading).cloned().collect()
}

fn class(result: Result<(), PlatformSetupRunFailure>) -> PlatformSetupFailureClass {
    match result {
        Err(PlatformSetupRunFailure::Step(error)) => error.failure_class(),
        other => panic!("expected a step failure, got {other:?}"),
    }
}

#[tokio::test]
async fn creating_a_stopped_avd_wakes_an_open_catalog_watch_only_on_success() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/155
    let rig = rig(None, None);
    let mut changes = rig.provider.catalog_changes();
    let log = Log::default();
    let create = || run(&rig, PlatformSetupStepKind::CreateDevice, input(None), &log);
    assert_eq!(class(create().await), PlatformSetupFailureClass::Tool);
    assert_eq!(changes.try_next(), None);

    rig.fixture.install(IMAGE_FOLDER, "1", "AndroidVersion.ApiLevel=36\n");
    create().await.unwrap();
    assert_eq!(changes.try_next(), Some(()));
    assert!(rig.fixture.avd_home.join("Trail_Pixel_9.avd/config.ini").is_file());
}

#[tokio::test]
async fn the_whole_plan_on_an_empty_sdk_installs_everything_and_creates_the_avd() {
    let rig = rig(None, None);
    let before = rig.provider.detect().await;
    assert_eq!(before.reason, Some(PlatformSetupReason::ToolsMissing));
    let total: i64 = rig.sizes.iter().sum();
    let log = Log::default();
    for step in before.plan {
        run(&rig, step.kind, input(step.component.as_deref()), &log).await.unwrap();
    }

    let sdk = &rig.fixture.sdk;
    for relative in ["platform-tools", "emulator", IMAGE_FOLDER] {
        assert!(sdk.join(relative).join("source.properties").exists(), "{relative}");
    }
    assert!(names_in(&sdk.join(".temp")).is_empty());
    for id in LICENSES {
        assert!(AndroidLicenseStore.is_accepted(id, sdk));
    }
    assert!(rig.fixture.avd_home.join("Trail_Pixel_9.ini").exists());
    let config = read(&rig.fixture.avd_home.join("Trail_Pixel_9.avd/config.ini"));
    for line in [
        "image.sysdir.1=system-images/android-36/google_apis/arm64-v8a/",
        "hw.lcd.width=1080",
        "hw.lcd.height=2424",
        "hw.lcd.density=420",
        "hw.device.name=pixel_9",
        // The skin fetch failed, softly.
        "showDeviceFrame=no",
    ] {
        assert!(config.contains(line), "{line}");
    }

    // One bar for the job: the total never changes, the bytes only grow, the end is the total.
    let downloads = downloading(&log);
    assert!(downloads.iter().all(|p| p.bytes_total == Some(total)));
    let done: Vec<i64> = downloads.iter().filter_map(|p| p.bytes_done).collect();
    assert!(done.is_sorted());
    assert_eq!(done.last(), Some(&total));
    assert!(downloads.iter().all(|p| p.resumed_from_bytes.is_none()));
    let phases: Vec<_> = log.lock().unwrap().iter().map(|p| p.phase).collect();
    assert!(phases.contains(&PlatformSetupPhase::Installing));
    assert!(phases.contains(&PlatformSetupPhase::Creating));

    let after = rig.provider.detect().await;
    assert_eq!(after.status, PlatformSetupStatus::Ready);
    assert!(after.device.unwrap().exists);
}

#[tokio::test]
async fn a_partial_download_resumes_with_a_range_request_and_reports_it() {
    let rig = rig(None, None);
    let temp = rig.fixture.sdk.join(".temp");
    let image = &packages()[2];
    write(&temp.join("trail-system-images_android-36_google_apis_arm64-v8a-37.0.1.zip.part"), &image.data[..50_000]);
    let log = Log::default();
    run(&rig, PlatformSetupStepKind::Download, input(Some(IMAGE_PACKAGE)), &log).await.unwrap();

    assert_eq!(*rig.wire.ranges.lock().unwrap(), [Some(50_000)]);
    let downloads = downloading(&log);
    assert_eq!(downloads[0].resumed_from_bytes, Some(50_000));
    assert_eq!(downloads[0].bytes_done, Some(50_000));
    assert_eq!(downloads.last().unwrap().bytes_done, Some(rig.sizes[2]));
    assert!(names_in(&temp).iter().any(|name| name.ends_with(".zip")));
}

#[tokio::test]
async fn the_progress_bar_starts_fresh_after_a_job_ends_without_a_device() {
    let rig = rig(None, None);
    run(&rig, PlatformSetupStepKind::Download, input(Some("platform-tools")), &Log::default()).await.unwrap();
    rig.provider.run_ended().await;

    let log = Log::default();
    run(&rig, PlatformSetupStepKind::Download, input(Some("emulator")), &log).await.unwrap();
    assert_eq!(downloading(&log).last().unwrap().bytes_done, Some(rig.sizes[1]));
}

#[tokio::test]
async fn install_takes_the_zip_of_the_manifest_revision() {
    let rig = rig(None, None);
    run(&rig, PlatformSetupStepKind::Download, input(Some("platform-tools")), &Log::default()).await.unwrap();
    let temp = rig.fixture.sdk.join(".temp");
    let decoy = temp.join("trail-platform-tools-9.0.0.zip");
    write(&decoy, "decoy");

    run(&rig, PlatformSetupStepKind::Install, input(Some("platform-tools")), &Log::default()).await.unwrap();
    assert!(decoy.exists());
    assert!(!temp.join("trail-platform-tools-37.0.1.zip").exists());
    assert!(rig.fixture.sdk.join("platform-tools/source.properties").exists());
}

#[tokio::test]
async fn a_cancel_discards_trail_leftovers_and_nothing_else() {
    let rig = rig(None, None);
    let temp = rig.fixture.sdk.join(".temp");
    for name in ["trail-a.zip", "trail-a.zip.part", "x-a/file", "other-tool.zip"] {
        write(&temp.join(name), "x");
    }
    rig.provider.discard_partial_work().await;
    assert_eq!(names_in(&temp), ["other-tool.zip"]);
}

#[tokio::test]
async fn a_license_the_caller_did_not_accept_stops_the_run_before_anything_downloads() {
    let rig = rig(None, None);
    let input = PlatformSetupRunInput { accepted_licenses: Vec::new(), ..input(Some("platform-tools")) };
    let result = run(&rig, PlatformSetupStepKind::Download, input, &Log::default()).await;
    assert_eq!(class(result), PlatformSetupFailureClass::Unknown);
    assert!(!rig.fixture.sdk.join(".temp").exists());
}

#[tokio::test]
async fn a_checksum_mismatch_is_an_integrity_failure() {
    let rig = rig(Some("emulator"), None);
    let result = run(&rig, PlatformSetupStepKind::Download, input(Some("emulator")), &Log::default()).await;
    assert_eq!(class(result), PlatformSetupFailureClass::Integrity);
}

#[tokio::test]
async fn a_dropped_connection_is_a_network_failure_and_keeps_the_partial() {
    let rig = rig(None, Some(20_000));
    let result = run(&rig, PlatformSetupStepKind::Download, input(Some(IMAGE_PACKAGE)), &Log::default()).await;
    assert_eq!(class(result), PlatformSetupFailureClass::Network);
    let parts = names_in(&rig.fixture.sdk.join(".temp"));
    assert_eq!(parts.iter().filter(|name| name.ends_with(".part")).count(), 1);
}

#[tokio::test]
async fn license_text_comes_from_the_manifest_and_an_unknown_id_is_target_not_found() {
    let rig = rig(None, None);
    assert_eq!(rig.provider.license_text("android-sdk-license").await, TrailResult::Ok("SDK terms".to_owned()));
    let error = rig.provider.license_text("nope").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    assert_eq!(error.detail_value("id"), Some("nope"));
}

#[tokio::test]
async fn a_requested_model_trail_does_not_create_has_no_plan() {
    let rig = rig(None, None);
    let requested =
        PlatformSetupRunInput { device_type_id: Some("nexus_one".to_owned()), ..PlatformSetupRunInput::default() };
    let entry = rig.provider.detect_requested(&requested).await.unwrap();
    assert!(entry.plan.is_empty() && entry.licenses.is_empty());
    assert_eq!(entry.reason, Some(PlatformSetupReason::DeviceMissing));
}

#[tokio::test]
async fn a_new_name_in_a_watched_folder_signals_a_change() {
    let rig = rig(None, None);
    let mut changes = rig.provider.changes();
    write(&rig.fixture.avd_home.join("Ada.ini"), "path=x\n");
    assert_eq!(changes.next().await, Some(()));
}

#[tokio::test]
async fn a_folder_that_appears_later_is_watched_too() {
    let rig = rig(None, None);
    let images = rig.fixture.sdk.join("system-images");
    let mut changes = rig.provider.changes();
    std::fs::create_dir_all(&images).unwrap();
    assert_eq!(changes.next().await, Some(()));
    std::fs::create_dir(images.join("android-99")).unwrap();
    assert_eq!(changes.next().await, Some(()));
}

const DOTTED_IMAGE: &str = "system-images;android-37.0;google_apis;arm64-v8a";

#[tokio::test]
async fn api_37_downloads_installs_and_reuses_the_exact_repository_image() {
    let rig = rig_with_image(None, None, DOTTED_IMAGE);
    let requested = PlatformSetupRunInput {
        system_version: Some("37".to_owned()),
        device_name: Some("Example".to_owned()),
        ..input(None)
    };
    let entry = rig.provider.detect_requested(&requested).await.unwrap();
    let catalog = entry.catalog.unwrap();
    assert_eq!(catalog.systems.len(), 1);
    assert_eq!(catalog.systems[0].build.as_deref(), Some("37"));
    assert_eq!(catalog.systems[0].download_bytes, Some(rig.sizes[2]));
    assert_eq!(entry.plan[4].component.as_deref(), Some(DOTTED_IMAGE));
    assert_eq!(entry.plan[5].component.as_deref(), Some(DOTTED_IMAGE));
    let log = Log::default();
    for step in entry.plan {
        let mut request = requested.clone();
        request.component = step.component;
        run(&rig, step.kind, request, &log).await.unwrap();
    }
    let folder = "system-images/android-37.0/google_apis/arm64-v8a/";
    assert!(read(&rig.fixture.avd_home.join("Example.ini")).contains("target=android-37.0\n"));
    assert!(rig.fixture.sdk.join(folder).join("source.properties").exists());
    let config = read(&rig.fixture.avd_home.join("Example.avd/config.ini"));
    assert!(config.contains(&format!("image.sysdir.1={folder}\n")));
    assert!(config.contains("target=android-37.0\n"));
    let again = rig.provider.detect_requested(&requested).await.unwrap();
    assert_eq!(again.plan.len(), 1);
    assert_eq!(again.plan[0].kind, PlatformSetupStepKind::CreateDevice);
    assert!(again.catalog.unwrap().systems[0].installed);
}

#[tokio::test]
async fn api_37_uses_a_local_dotted_image_even_when_the_repository_has_only_36() {
    let rig = rig(None, None);
    rig.fixture.install("platform-tools", "37", "");
    rig.fixture.install("emulator", "37", "");
    rig.fixture.install("system-images/android-37.0/google_apis/arm64-v8a", "1", "AndroidVersion.ApiLevel=37\n");
    for version in ["37", "37.0"] {
        let request = PlatformSetupRunInput { system_version: Some(version.to_owned()), ..input(None) };
        let entry = rig.provider.detect_requested(&request).await.unwrap();
        assert!(entry.system.unwrap().installed);
        assert!(entry.licenses.is_empty());
        assert_eq!(entry.plan.len(), 1);
        assert_eq!(entry.plan[0].kind, PlatformSetupStepKind::CreateDevice);
        let catalog = entry.catalog.unwrap();
        assert_eq!(catalog.systems[0].build.as_deref(), Some("37"));
        assert!(catalog.systems[0].installed);
    }
}

#[tokio::test]
async fn api_37_missing_from_the_sdk_and_catalog_is_refused_before_download() {
    let rig = rig(None, None);
    for version in ["37", "37.1", "preview"] {
        let request = PlatformSetupRunInput { system_version: Some(version.to_owned()), ..input(None) };
        let error = rig.provider.detect_requested(&request).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        assert!(error.message.contains("trail setup catalog android"));
        if version == "37" {
            assert!(error.message.contains("Android API 37"));
        }
    }
    assert!(!rig.fixture.sdk.join(".temp").exists());
}
