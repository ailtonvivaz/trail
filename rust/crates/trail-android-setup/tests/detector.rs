use crate::support;

use std::sync::Arc;

use support::*;
use trail_android_setup::*;
use trail_device::{
    PlatformComponentFact, PlatformDeviceFact, PlatformSetupBlock, PlatformSetupEntry, PlatformSetupReason,
    PlatformSetupStatus, PlatformSetupStepKind, PlatformSystemFact,
};

async fn detect(detector: &AndroidSetupDetector) -> PlatformSetupEntry {
    detector.detect(None, None, false).await
}

fn steps(entry: &PlatformSetupEntry) -> Vec<String> {
    entry
        .plan
        .iter()
        .map(|step| format!("{}:{}", step.kind.as_str(), step.component.as_deref().unwrap_or("-")))
        .collect()
}

fn license_ids(entry: &PlatformSetupEntry) -> Vec<&str> {
    entry.licenses.iter().map(|license| license.id.as_str()).collect()
}

fn component(id: &str, installed: bool, version: Option<&str>, path: Option<String>) -> PlatformComponentFact {
    PlatformComponentFact {
        distribution: None,
        id: id.to_owned(),
        installed,
        version: version.map(str::to_owned),
        path,
    }
}

fn device(name: &str, exists: bool) -> Option<PlatformDeviceFact> {
    Some(PlatformDeviceFact { name: name.to_owned(), model_id: Some("pixel_9".to_owned()), exists })
}

fn system(version: &str, build: &str) -> Option<PlatformSystemFact> {
    Some(PlatformSystemFact {
        name: "Android".to_owned(),
        version: version.to_owned(),
        build: Some(build.to_owned()),
        installed: true,
    })
}

fn image_steps() -> [String; 2] {
    [format!("download:{IMAGE_PACKAGE}"), format!("install:{IMAGE_PACKAGE}")]
}

fn loose() -> AndroidAdbPresence {
    AndroidAdbPresence::Loose { path: "/usr/local/bin/adb".to_owned() }
}

/// Tools and emulator installed.
fn tooled(emulator: &str) -> SdkFixture {
    let fixture = SdkFixture::new();
    fixture.install("platform-tools", "37.0.0", "");
    fixture.install("emulator", emulator, "");
    fixture
}

fn on_api(api: u32) -> String {
    format!("system-images/android-{api}/google_apis/arm64-v8a/")
}

#[tokio::test]
async fn an_empty_host_needs_all_three_packages_both_licenses_and_the_device() {
    let fixture = SdkFixture::new();
    let entry = detect(&fixture.detector(false, Some(sample_manifest()))).await;

    assert_eq!(entry.status, PlatformSetupStatus::NeedsAction);
    assert_eq!(entry.reason, Some(PlatformSetupReason::ToolsMissing));
    let [download_image, install_image] = image_steps();
    assert_eq!(
        steps(&entry),
        [
            "download:platform-tools",
            "install:platform-tools",
            "download:emulator",
            "install:emulator",
            &download_image,
            &install_image,
            "create_device:-",
        ]
    );
    let downloads: Vec<i64> = entry.plan.iter().filter_map(|step| step.download_bytes).collect();
    assert_eq!(downloads, [15_000_000, 400_000_000, 1_900_000_000]);
    assert_eq!(license_ids(&entry), ["android-sdk-license", "android-sdk-arm-dbt-license"]);
    assert!(entry.licenses.iter().all(|license| !license.accepted));
    assert_eq!(entry.system.as_ref().map(|system| (system.version.as_str(), system.installed)), Some(("16", false)));
    assert_eq!(entry.device, device("Pixel 9", false));
    assert!(entry.plan.iter().all(|step| step.blocked_by.is_none()));
    let catalog = entry.catalog.unwrap();
    assert_eq!(catalog.models.len(), 5);
    assert_eq!(catalog.systems.len(), 1);
    assert_eq!(catalog.systems[0].download_bytes, Some(1_900_000_000));
}

#[tokio::test]
async fn an_adb_in_a_platform_tools_folder_is_present_so_nothing_downloads_it() {
    let fixture = SdkFixture::new();
    let mut detector = fixture.detector(false, Some(sample_manifest()));
    let path = "/opt/homebrew/bin/adb".to_owned();
    with_adb(&mut detector, AndroidAdbPresence::Revisioned { path: path.clone(), revision: "37.0.1".to_owned() });
    let entry = detect(&detector).await;

    assert!(!steps(&entry).iter().any(|step| step.ends_with(":platform-tools")));
    assert_eq!(steps(&entry)[0], "download:emulator");
    assert_eq!(
        entry.components,
        [component("platform-tools", true, Some("37.0.1"), Some(path)), component("emulator", false, None, None),]
    );
    assert_eq!(entry.reason, Some(PlatformSetupReason::ToolsMissing));
    assert_eq!(license_ids(&entry), ["android-sdk-license", "android-sdk-arm-dbt-license"]);
}

#[tokio::test]
async fn a_loose_adb_that_runs_is_used_as_is() {
    let fixture = SdkFixture::new();
    let mut detector = fixture.detector(false, Some(sample_manifest()));
    with_adb(&mut detector, loose());
    let entry = detect(&detector).await;
    assert!(!steps(&entry).iter().any(|step| step.ends_with(":platform-tools")));
    assert_eq!(entry.components[0], component("platform-tools", true, None, Some("/usr/local/bin/adb".to_owned())));
}

#[tokio::test]
async fn adb_only_plans_platform_tools_alone_with_its_license() {
    let fixture = SdkFixture::new();
    let mut detector = fixture.detector(false, Some(sample_manifest()));
    let entry = detector.detect(None, None, true).await;
    assert_eq!(steps(&entry), ["download:platform-tools", "install:platform-tools"]);
    assert_eq!(license_ids(&entry), ["android-sdk-license"]);
    assert_eq!(entry.reason, Some(PlatformSetupReason::ToolsMissing));

    with_adb(&mut detector, loose());
    let entry = detector.detect(None, None, true).await;
    assert!(entry.plan.is_empty());
    assert!(entry.licenses.is_empty());
}

#[tokio::test]
async fn a_missing_adb_still_downloads_platform_tools() {
    let fixture = SdkFixture::new();
    let entry = detect(&fixture.detector(false, Some(sample_manifest()))).await;
    assert_eq!(steps(&entry)[0], "download:platform-tools");
    assert_eq!(
        entry.components,
        [component("platform-tools", false, None, None), component("emulator", false, None, None)]
    );
}

#[tokio::test]
async fn the_sdk_adb_comes_first_and_a_host_adb_never_changes_the_plan() {
    let fixture = tooled("36.1.9");
    let mut detector = fixture.detector(true, Some(sample_manifest()));
    with_adb(
        &mut detector,
        AndroidAdbPresence::Revisioned { path: "/opt/homebrew/bin/adb".to_owned(), revision: "37.0.1".to_owned() },
    );
    let entry = detect(&detector).await;

    assert_eq!(entry.toolchain.as_ref().map(|tool| tool.version.as_str()), Some("36.1.9"));
    let path = |folder: &str, name: &str| Some(fixture.sdk.join(folder).join(name).to_string_lossy().into_owned());
    assert_eq!(
        entry.components,
        [
            component("platform-tools", true, Some("37.0.0"), path("platform-tools", "adb")),
            component("emulator", true, Some("36.1.9"), path("emulator", "emulator")),
        ]
    );
    assert!(!steps(&entry).iter().any(|step| step.ends_with(":platform-tools")));
}

#[tokio::test]
async fn without_the_emulator_the_size_is_emulator_plus_image_or_the_emulator_alone() {
    let fixture = SdkFixture::new();
    fixture.install("platform-tools", "37.0.1", "");
    let total = |entry: &PlatformSetupEntry| entry.plan.iter().filter_map(|step| step.download_bytes).sum::<i64>();
    let without_image = detect(&fixture.detector(true, Some(sample_manifest()))).await;
    assert_eq!(total(&without_image), 2_300_000_000);

    fixture.install(IMAGE_FOLDER, "1", "");
    let with_image = detect(&fixture.detector(true, Some(sample_manifest()))).await;
    assert_eq!(total(&with_image), 400_000_000);
}

#[tokio::test]
async fn the_disk_peak_counts_what_is_installed_so_far_the_zip_its_extraction_and_the_margin() {
    let fixture = SdkFixture::new();
    let entry = detect(&fixture.detector(false, Some(sample_manifest()))).await;
    let peaks: Vec<i64> = entry
        .plan
        .iter()
        .filter(|step| step.kind == PlatformSetupStepKind::Download)
        .filter_map(|step| step.peak_disk_bytes)
        .collect();
    let margin = AndroidSetupDetector::DISK_MARGIN_BYTES;
    let tools = 15_000_000 * 23 / 10;
    let emulator = 400_000_000 * 29 / 10;
    assert_eq!(
        peaks,
        [
            15_000_000 + tools + margin,
            tools + 400_000_000 + emulator + margin,
            tools + emulator + 1_900_000_000 + 1_900_000_000 * 23 / 10 + margin,
        ]
    );
}

#[tokio::test]
async fn tools_and_licenses_present_with_an_orphan_ini_need_only_image_and_device() {
    let fixture = SdkFixture::new();
    fixture.install("platform-tools", "37.0.0", "");
    fixture.install("emulator", "36.1.9", "");
    fixture.accept_licenses();
    std::fs::create_dir_all(fixture.sdk.join("system-images")).unwrap();
    fixture.orphan_ini("Pixel_Old");

    let entry = detect(&fixture.detector(true, Some(sample_manifest()))).await;
    assert_eq!(entry.status, PlatformSetupStatus::NeedsAction);
    assert_eq!(entry.reason, Some(PlatformSetupReason::RuntimeMissing));
    let [download, install] = image_steps();
    assert_eq!(steps(&entry), [download.as_str(), install.as_str(), "create_device:-"]);
    assert!(entry.licenses.is_empty());
    let toolchain = entry.toolchain.unwrap();
    assert_eq!(toolchain.version, "36.1.9");
    assert_eq!(toolchain.path.as_deref(), fixture.sdk.to_str());
    assert!(!entry.device.unwrap().exists);
}

#[tokio::test]
async fn an_outdated_emulator_that_is_running_blocks_its_steps() {
    let fixture = tooled("34.2.1");
    fixture.install(IMAGE_FOLDER, "5", "Pkg.Dependencies=emulator#35.4.9\n");
    fixture.accept_licenses();
    fixture.avd("Trail_Pixel_9", &on_api(36));
    let mut detector = fixture.detector(true, Some(sample_manifest()));
    detector.running_emulator = Arc::new(|| Box::pin(async { Some("emulator-5554".to_owned()) }));
    let entry = detect(&detector).await;

    assert_eq!(entry.reason, Some(PlatformSetupReason::ToolsOutdated));
    assert_eq!(steps(&entry), ["download:emulator", "install:emulator"]);
    let in_use = Some(PlatformSetupBlock::DeviceInUse { device_id: "emulator-5554".to_owned() });
    assert!(entry.plan.iter().all(|step| step.blocked_by == in_use));
    assert!(entry.licenses.is_empty());
}

#[tokio::test]
async fn an_outdated_idle_emulator_updates_and_the_minimum_can_come_from_the_manifest() {
    let fixture = tooled("34.2.1");
    fixture.accept_licenses();
    let entry = detect(&fixture.detector(true, Some(sample_manifest()))).await;
    assert_eq!(steps(&entry)[..2], ["download:emulator", "install:emulator"]);
    assert!(entry.plan.iter().all(|step| step.blocked_by.is_none()));
    assert_ne!(entry.reason, Some(PlatformSetupReason::RuntimeMissing));
}

#[tokio::test]
async fn everything_installed_and_an_avd_on_the_image_is_ready() {
    let fixture = tooled("36.1.9");
    fixture.install(IMAGE_FOLDER, "5", "Pkg.Dependencies=emulator#35.4.9\n");
    fixture.avd("Trail_Pixel_9", &on_api(36));
    let entry = detect(&fixture.detector(true, Some(sample_manifest()))).await;
    assert_eq!(entry.status, PlatformSetupStatus::Ready);
    assert_eq!(entry.reason, None);
    assert!(entry.plan.is_empty());
    assert!(entry.system.unwrap().installed);
    assert_eq!(entry.device, device("Trail_Pixel_9", true));
}

#[tokio::test]
async fn an_avd_on_another_supported_api_is_ready_with_or_without_the_default_image() {
    for with_default in [false, true] {
        let fixture = tooled("36.1.9");
        if with_default {
            fixture.install(IMAGE_FOLDER, "5", "");
        }
        fixture.install("system-images/android-37/google_apis/arm64-v8a", "1", "AndroidVersion.ApiLevel=37\n");
        fixture.avd("Ada_Android", &on_api(37));
        let entry = detect(&fixture.detector(true, Some(sample_manifest()))).await;
        assert_eq!(entry.status, PlatformSetupStatus::Ready);
        assert!(entry.plan.is_empty());
        assert!(entry.licenses.is_empty());
        assert_eq!(entry.system, system("API 37", "37"));
        assert_eq!(entry.device, device("Ada_Android", true));
    }
}

#[tokio::test]
async fn an_avd_on_a_preview_folder_reads_the_api_level_of_the_image() {
    let fixture = tooled("36.1.9");
    let folder = "system-images/android-Baklava/google_apis/arm64-v8a";
    fixture.install(folder, "1", "AndroidVersion.ApiLevel=36\n");
    fixture.avd("Preview_AVD", &format!("{folder}/"));
    let entry = detect(&fixture.detector(true, Some(sample_manifest()))).await;
    assert_eq!(entry.status, PlatformSetupStatus::Ready);
    assert_eq!(entry.system, system("16", "36"));
    assert_eq!(entry.device, device("Preview_AVD", true));
}

#[tokio::test]
async fn an_avd_below_the_minimum_api_does_not_count() {
    let fixture = tooled("36.1.9");
    fixture.install(IMAGE_FOLDER, "5", "");
    fixture.install("system-images/android-25/google_apis/arm64-v8a", "1", "AndroidVersion.ApiLevel=25\n");
    fixture.avd("Too_Old_25", &on_api(25));
    let entry = detect(&fixture.detector(true, Some(sample_manifest()))).await;
    assert_eq!(entry.status, PlatformSetupStatus::NeedsAction);
    assert_eq!(entry.reason, Some(PlatformSetupReason::DeviceMissing));
    assert_eq!(steps(&entry), ["create_device:-"]);
}

#[tokio::test]
async fn an_avd_on_another_api_is_checked_against_its_own_image() {
    let fixture = tooled("34.2.1");
    let folder = "system-images/android-35/google_apis/arm64-v8a";
    fixture.install(folder, "5", "Pkg.Dependencies=emulator#34.0.0\n");
    fixture.avd("Stable_35", &on_api(35));
    let detector = fixture.detector(true, Some(sample_manifest()));
    let compatible = detect(&detector).await;
    assert_eq!(compatible.status, PlatformSetupStatus::Ready);
    assert!(compatible.plan.is_empty());

    fixture.install(folder, "6", "Pkg.Dependencies=emulator#35.4.9\n");
    let outdated = detect(&detector).await;
    assert_eq!(outdated.reason, Some(PlatformSetupReason::ToolsOutdated));
    assert_eq!(steps(&outdated), ["download:emulator", "install:emulator"]);
}

#[tokio::test]
async fn too_little_free_disk_blocks_the_steps_that_do_not_fit() {
    let fixture = SdkFixture::new();
    let mut detector = fixture.detector(false, Some(sample_manifest()));
    let free = 4 * GIGABYTE;
    detector.free_disk_bytes = Arc::new(move |_| Some(free));
    let entry = detect(&detector).await;

    let blocked: Vec<_> = entry.plan.iter().filter(|step| step.blocked_by.is_some()).collect();
    assert!(!blocked.is_empty());
    for step in blocked {
        let need_bytes = step.peak_disk_bytes.unwrap();
        assert!(need_bytes > free);
        assert_eq!(step.blocked_by, Some(PlatformSetupBlock::InsufficientDisk { need_bytes, free_bytes: free }));
    }
    assert!(entry.plan[0].blocked_by.is_none());
}

#[tokio::test]
async fn without_the_manifest_the_plan_stays_with_unknown_sizes_and_known_licenses() {
    let fixture = SdkFixture::new();
    let entry = detect(&fixture.detector(false, None)).await;
    assert_eq!(entry.reason, Some(PlatformSetupReason::ToolsMissing));
    assert_eq!(entry.plan.len(), 7);
    assert!(
        entry.plan.iter().all(|step| {
            step.download_bytes.is_none() && step.peak_disk_bytes.is_none() && step.blocked_by.is_none()
        })
    );
    assert_eq!(license_ids(&entry), ["android-sdk-license", "android-sdk-arm-dbt-license"]);
}

#[tokio::test]
async fn the_requested_api_picks_the_image() {
    let fixture = tooled("36.1.9");
    let entry = fixture.detector(true, Some(sample_manifest())).detect(Some(35), None, false).await;
    assert_eq!(entry.system.map(|system| system.version), Some("15".to_owned()));
    assert_eq!(entry.plan[0].component.as_deref(), Some("system-images;android-35;google_apis;arm64-v8a"));
}

#[tokio::test]
async fn an_x86_host_plans_the_x86_image() {
    let fixture = SdkFixture::new();
    let mut detector = fixture.detector(false, None);
    detector.host = AndroidRepositoryHost::new("linux", "x64");
    let entry = detect(&detector).await;
    assert!(steps(&entry).contains(&"download:system-images;android-36;google_apis;x86_64".to_owned()));
    assert_eq!(license_ids(&entry), ["android-sdk-license"]);
}

#[tokio::test]
async fn api_37_catalog_merges_installed_aliases_and_ignores_unusable_images() {
    let fixture = tooled("37.2.11");
    let mut manifest = sample_manifest();
    let image = manifest.packages.iter().find(|package| package.path == IMAGE_PACKAGE).unwrap().clone();
    for version in ["37.0", "37", "38.0", "39.0", "40.0-beta1", "41.1"] {
        let mut package = image.clone();
        package.path = IMAGE_PACKAGE.replace("android-36", &format!("android-{version}"));
        match version {
            "38.0" => package.channel = "channel-1".to_owned(),
            "39.0" => package.archives.clear(),
            _ => {}
        }
        manifest.packages.push(package);
    }
    fixture.install("system-images/android-37.0/google_apis/arm64-v8a", "1", "");
    fixture.install("system-images/android-42.0/google_apis/x86_64", "1", "");
    let entry = fixture.detector(true, Some(manifest)).detect(Some(37), None, false).await;
    let systems = &entry.catalog.as_ref().unwrap().systems;
    assert_eq!(systems.iter().map(|s| s.build.as_deref()).collect::<Vec<_>>(), [Some("37"), Some("36")]);
    assert!(systems[0].installed);
    assert_eq!(systems[0].download_bytes, None);
    assert_eq!(steps(&entry), ["create_device:-"]);
}

#[tokio::test]
async fn api_37_prefers_an_installed_plain_image_to_a_dotted_download() {
    let fixture = tooled("37.2.11");
    fixture.install("system-images/android-37/google_apis/arm64-v8a", "1", "");
    let mut manifest = sample_manifest();
    let image = manifest.packages.iter_mut().find(|package| package.path == IMAGE_PACKAGE).unwrap();
    image.path = IMAGE_PACKAGE.replace("android-36", "android-37.0");
    let entry = fixture.detector(true, Some(manifest)).detect(Some(37), None, false).await;
    assert_eq!(steps(&entry), ["create_device:-"]);
    let catalog = entry.catalog.unwrap();
    assert_eq!(catalog.systems.len(), 1);
    assert!(catalog.systems[0].installed);
}

#[tokio::test]
async fn api_37_uses_the_linux_x86_archive_and_its_emulator_dependency() {
    let fixture = tooled("36.1.9");
    let mut manifest = sample_manifest();
    let image = manifest.packages.iter_mut().find(|package| package.path == IMAGE_PACKAGE).unwrap();
    image.path = "system-images;android-37.0;google_apis;x86_64".to_owned();
    image.dependencies[0].min_revision = Some(AndroidRepositoryRevision::new(37, 2, 11));
    image.license_id = Some("android-sdk-license".to_owned());
    let mut detector = fixture.detector(true, Some(manifest));
    detector.host = AndroidRepositoryHost::new("linux", "x64");
    let entry = detector.detect(Some(37), None, false).await;
    assert_eq!(
        steps(&entry),
        [
            "download:emulator",
            "install:emulator",
            "download:system-images;android-37.0;google_apis;x86_64",
            "install:system-images;android-37.0;google_apis;x86_64",
            "create_device:-",
        ]
    );
    assert_eq!(license_ids(&entry), ["android-sdk-license"]);
}
