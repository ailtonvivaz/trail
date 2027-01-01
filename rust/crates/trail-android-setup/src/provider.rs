//! The Android side of platform setup.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use trail_android::command::SubprocessRunner;
use trail_android::tooling::HostEnvironment;
use trail_base::{
    ChangeSignal, ContinuousRuntimeClock, DevicePlatform, EventStream, OnDrop, SharedClock, TrailError, TrailErrorCode,
    TrailResult,
};
use trail_device::{
    PlatformSetupEntry, PlatformSetupFailureClass, PlatformSetupPhase, PlatformSetupProgress,
    PlatformSetupProgressSink, PlatformSetupProvider, PlatformSetupReason, PlatformSetupRunError,
    PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStepKind,
};
use trail_logging::{Area, LogValue, Logger};
use trail_setup_download::file_size;

use crate::ImageVersion;
use crate::avd_writer::{AndroidAVDSpec, AndroidAVDWriteError, AndroidAVDWriter, AndroidSkinFetcher, default_avd_home};
use crate::detector::{
    AdbPresenceSource, AndroidAddDevice, AndroidSetupComponent, AndroidSetupDetector, FreeDiskSource, ManifestSource,
    RunningEmulatorSource, SdkRootSource,
};
use crate::device_models::{AndroidDeviceModel, AndroidDeviceModels};
use crate::disk::system_free_disk_bytes;
use crate::downloader::{AndroidPackageDownloadError, AndroidPackageDownloader, PackageDownload, ReqwestTransport};
use crate::files;
use crate::host_adb::{AndroidLooseAdbHealth, host_adb_presence, host_adb_watch_folders};
use crate::installer::{AndroidPackageInstallError, AndroidPackageInstaller, sanitize};
use crate::license_store::AndroidLicenseError;
use crate::manifest::{
    AndroidRepositoryHost, AndroidRepositoryManifest, AndroidRepositoryManifestCache, AndroidRepositoryManifestError,
    AndroidRepositoryPackage, AndroidRepositoryRevision, system_wall_clock,
};
use crate::watcher::watch_names;

static LOG: Logger = Logger::new(Area::Android, "setup.provider");

const DEFAULT_DEVICE_NAME: &str = "Trail_Pixel_9";
const DEFAULT_DISPLAY_NAME: &str = "Trail Pixel 9";
/// The service wakes observers on every update, so progress is reported at most once per this many
/// bytes.
const PROGRESS_GRANULARITY: i64 = 256 * 1024;

pub type WatchFoldersSource = Arc<dyn Fn() -> Vec<PathBuf> + Send + Sync>;

/// What the provider is made of; `new` fills the production pieces around the three that have no
/// default.
pub struct AndroidSetupParts {
    pub sdk_root: SdkRootSource,
    pub default_sdk_root: PathBuf,
    pub avd_home: PathBuf,
    pub manifest_cache: AndroidRepositoryManifestCache,
    pub downloader: AndroidPackageDownloader,
    pub installer: AndroidPackageInstaller,
    pub skin_fetcher: AndroidSkinFetcher,
    pub running_emulator: RunningEmulatorSource,
    pub free_disk_bytes: FreeDiskSource,
    pub adb: AdbPresenceSource,
    pub adb_watch_folders: WatchFoldersSource,
    pub host: AndroidRepositoryHost,
    pub clock: SharedClock,
}

impl AndroidSetupParts {
    pub fn new(
        sdk_root: SdkRootSource,
        default_sdk_root: impl Into<PathBuf>,
        avd_home: impl Into<PathBuf>,
        manifest_cache: AndroidRepositoryManifestCache,
    ) -> Self {
        Self {
            sdk_root,
            default_sdk_root: default_sdk_root.into(),
            avd_home: avd_home.into(),
            manifest_cache,
            downloader: AndroidPackageDownloader::default(),
            installer: AndroidPackageInstaller::default(),
            skin_fetcher: AndroidSkinFetcher::default(),
            running_emulator: Arc::new(|| Box::pin(async { None })),
            free_disk_bytes: Arc::new(system_free_disk_bytes),
            adb: Arc::new(|| Box::pin(async { crate::detector::AndroidAdbPresence::None })),
            adb_watch_folders: Arc::new(Vec::new),
            host: AndroidRepositoryHost::current(),
            clock: ContinuousRuntimeClock::shared(),
        }
    }
}

struct CachedManifest(AndroidRepositoryManifestCache);

#[async_trait]
impl ManifestSource for CachedManifest {
    async fn manifest(&self) -> Option<AndroidRepositoryManifest> {
        self.0
            .load_manifest(false)
            .await
            .inspect_err(|error| LOG.debug("Repository manifest unavailable", &[("error", LogValue::error(error))]))
            .ok()
    }
}

/// The job's single download bar: the total over every download the plan needs, and what earlier
/// components already finished. Reset when a run ends (failure, cancel or the device is created).
#[derive(Debug, Clone, Copy, Default)]
struct Aggregate {
    total: Option<i64>,
    base: i64,
}

/// Turns the downloader's per-package byte counts into job-wide progress.
struct Reporter {
    aggregate: Aggregate,
    emit: PlatformSetupProgressSink,
    state: Mutex<(Option<i64>, i64)>,
}

impl Reporter {
    fn new(aggregate: Aggregate, resumed_from: Option<i64>, emit: PlatformSetupProgressSink) -> Self {
        Self { aggregate, emit, state: Mutex::new((resumed_from, -1)) }
    }

    fn report(&self, done: i64, total: i64) {
        let resumed_from = {
            let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
            let last = state.1;
            if last >= 0 && done < total && done - last < PROGRESS_GRANULARITY {
                return;
            }
            state.1 = done;
            state.0.take()
        };
        let mut progress = PlatformSetupProgress::new(PlatformSetupPhase::Downloading);
        progress.bytes_done = Some(self.aggregate.base.saturating_add(done));
        progress.bytes_total = Some(self.aggregate.total.unwrap_or(total));
        progress.resumed_from_bytes = resumed_from;
        (self.emit)(progress);
    }
}

/// The Android side of platform setup: detects what is missing between "nothing" and "a Pixel 9 on
/// Android 16 in the device list", and installs it into the SDK without `sdkmanager`.
///
/// Steps the service runs, per planned component: `download` (resumable, SHA-1 checked, into
/// `<sdk>/.temp`), `install` (extract, swap in), then one `createDevice` (an AVD written without
/// `avdmanager`). Licenses the caller accepted are recorded just before the first package that needs
/// them.
pub struct AndroidPlatformSetupProvider {
    detector: AndroidSetupDetector,
    adb_watch_folders: WatchFoldersSource,
    manifest_cache: AndroidRepositoryManifestCache,
    downloader: AndroidPackageDownloader,
    installer: AndroidPackageInstaller,
    avd_writer: AndroidAVDWriter,
    catalog_changes: ChangeSignal<()>,
    skin_fetcher: AndroidSkinFetcher,
    clock: SharedClock,
    aggregate: Mutex<Aggregate>,
}

/// The SDK the host tooling finds: `ANDROID_HOME`, `ANDROID_SDK_ROOT`, then the Android Studio
/// default, whichever exists first.
fn resolved_sdk_root(environment: &HostEnvironment) -> Option<PathBuf> {
    ["ANDROID_HOME", "ANDROID_SDK_ROOT"]
        .into_iter()
        .filter_map(|name| environment.value(name).filter(|value| !value.is_empty()).map(str::to_owned))
        .chain(environment.known_sdk_roots())
        .map(PathBuf::from)
        .find(|root| root.is_dir())
}

/// Where Android Studio puts the SDK on this host.
fn known_sdk_root(environment: &HostEnvironment, host: AndroidRepositoryHost) -> PathBuf {
    let roots = environment.known_sdk_roots();
    let root = if host.os == "linux" { roots.last() } else { roots.first() };
    root.map(PathBuf::from).unwrap_or_else(|| {
        LOG.debug("No home folder for the default SDK location", &[]);
        PathBuf::from("Android").join("Sdk")
    })
}

impl AndroidPlatformSetupProvider {
    /// The production wiring: the SDK Android tooling resolves (else Android Studio's default), the
    /// manifest cached under `cache_directory` (`TRAIL_HOME/cache/android-repository`).
    /// `running_emulator` answers the id of an emulator running now.
    pub fn production(cache_directory: impl Into<PathBuf>, running_emulator: RunningEmulatorSource) -> Self {
        let cache =
            AndroidRepositoryManifestCache::new(cache_directory, Arc::new(ReqwestTransport), system_wall_clock());
        let host = AndroidRepositoryHost::current();
        let default_root = known_sdk_root(&HostEnvironment::process(), host);
        let mut parts = AndroidSetupParts::new(
            Arc::new(|| resolved_sdk_root(&HostEnvironment::process())),
            default_root,
            default_avd_home(),
            cache,
        );
        parts.running_emulator = running_emulator;
        parts.adb = Arc::new(|| {
            Box::pin(async {
                host_adb_presence(&HostEnvironment::process(), &SubprocessRunner, AndroidLooseAdbHealth::shared()).await
            })
        });
        parts.adb_watch_folders = Arc::new(|| host_adb_watch_folders(&HostEnvironment::process()));
        Self::new(parts)
    }

    pub fn new(parts: AndroidSetupParts) -> Self {
        let mut detector = AndroidSetupDetector::new(
            parts.sdk_root,
            parts.default_sdk_root,
            parts.avd_home.clone(),
            Arc::new(CachedManifest(parts.manifest_cache.clone())),
        );
        detector.running_emulator = parts.running_emulator;
        detector.free_disk_bytes = parts.free_disk_bytes;
        detector.host = parts.host;
        detector.adb = parts.adb;
        Self {
            detector,
            adb_watch_folders: parts.adb_watch_folders,
            manifest_cache: parts.manifest_cache,
            downloader: parts.downloader,
            installer: parts.installer,
            avd_writer: AndroidAVDWriter::new(parts.avd_home),
            catalog_changes: ChangeSignal::new(),
            skin_fetcher: parts.skin_fetcher,
            clock: parts.clock,
            aggregate: Mutex::default(),
        }
    }

    /// A newly created AVD is stopped, so adb's connected-device list does not change.
    pub fn catalog_changes(&self) -> EventStream<()> {
        self.catalog_changes.changes(None)
    }

    fn aggregate(&self) -> std::sync::MutexGuard<'_, Aggregate> {
        self.aggregate.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn reset_aggregate(&self) {
        *self.aggregate() = Aggregate::default();
    }

    fn model(input: &PlatformSetupRunInput) -> Option<AndroidDeviceModel> {
        AndroidDeviceModels::model(input.device_type_id.as_deref().unwrap_or(AndroidSetupDetector::PROFILE_ID))
    }

    fn requested_api_level(input: &PlatformSetupRunInput) -> TrailResult<Option<u32>> {
        input
            .system_version
            .as_deref()
            .map(|value| {
                ImageVersion::parse(value).map(|version| version.level).ok_or_else(|| {
                    TrailError::new(
                        TrailErrorCode::InvalidArgument,
                        "Choose an Android API level from `trail setup catalog android`.",
                    )
                })
            })
            .transpose()
    }

    fn component(&self, input: &PlatformSetupRunInput) -> Result<AndroidSetupComponent, PlatformSetupRunFailure> {
        input
            .component
            .as_deref()
            .and_then(|path| AndroidSetupComponent::from_package_path(path, self.detector.host))
            .ok_or_else(|| {
                let component = input.component.as_deref().unwrap_or("nil");
                failed(PlatformSetupFailureClass::Unknown, format!("step without a known component: {component}"))
            })
    }

    async fn load_manifest(&self) -> Result<AndroidRepositoryManifest, AndroidRepositoryManifestError> {
        self.manifest_cache.load_manifest(false).await.inspect_err(|error| {
            LOG.debug("Repository manifest could not be loaded", &[("error", LogValue::error(error))]);
        })
    }

    fn planned_package<'a>(
        &self,
        manifest: &'a AndroidRepositoryManifest,
        path: &str,
        message: &'static str,
    ) -> Result<&'a AndroidRepositoryPackage, PlatformSetupRunFailure> {
        manifest.latest(path, self.detector.host).ok_or_else(|| {
            LOG.debug(message, &[("package", LogValue::private(path))]);
            missing_package()
        })
    }

    async fn download(
        &self,
        input: &PlatformSetupRunInput,
        progress: &PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        let host = self.detector.host;
        let sdk = self.detector.target_sdk_root();
        let component = self.component(input)?;
        progress(PlatformSetupProgress::new(PlatformSetupPhase::Preparing));

        let path = component.package_path(host);
        let manifest = self.load_manifest().await.map_err(|error| manifest_failure(&error))?;
        let package = self.planned_package(&manifest, &path, "Package not in the manifest")?;
        let archive = package.archive(host.os, host.arch).ok_or_else(missing_package)?;

        self.accept_license(package, component, input, &sdk)?;

        // The job's bar is one: the sum of every download the plan still needs.
        if self.aggregate().total.is_none() {
            let entry = self.detect_requested(input).await?;
            let total = entry
                .plan
                .iter()
                .filter(|step| step.kind == PlatformSetupStepKind::Download)
                .filter_map(|step| step.download_bytes)
                .fold(0, i64::saturating_add);
            *self.aggregate() = Aggregate { total: Some(total.max(archive.size_bytes)), base: 0 };
        }

        let temp = sdk.join(".temp");
        let stem = zip_stem(&package.path, package.revision);
        let download = PackageDownload {
            url: archive.url.clone(),
            expected_size: archive.size_bytes,
            expected_sha1: Some(archive.sha1.clone()),
            partial_path: temp.join(format!("{stem}.zip.part")),
            destination_path: temp.join(format!("{stem}.zip")),
        };
        let resumed_from = Some(file_size(&download.partial_path)).filter(|size| *size > 0);
        let aggregate = *self.aggregate();
        let reporter = Reporter::new(aggregate, resumed_from, progress.clone());
        self.downloader
            .download(&download, &|done, total| reporter.report(done, total))
            .await
            .map_err(|error| download_failure(&error))?;
        let mut aggregate = self.aggregate();
        aggregate.base = aggregate.base.saturating_add(archive.size_bytes);
        Ok(())
    }

    async fn install(
        &self,
        input: &PlatformSetupRunInput,
        progress: &PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        let sdk = self.detector.target_sdk_root();
        let path = self.component(input)?.package_path(self.detector.host);
        progress(PlatformSetupProgress::new(PlatformSetupPhase::Installing));
        let manifest = self.load_manifest().await.map_err(|error| manifest_failure(&error))?;
        let package = self.planned_package(&manifest, &path, "Package not in the manifest at install")?;
        // The zip a finished download of exactly this revision left.
        let zip = sdk.join(".temp").join(format!("{}.zip", zip_stem(&package.path, package.revision)));
        if !zip.exists() {
            LOG.debug("No downloaded package to install", &[("package", LogValue::private(&path))]);
            return Err(failed(PlatformSetupFailureClass::Unknown, "downloaded package not found"));
        }
        self.installer.install(&zip, &path, &sdk).await.map_err(|error| install_failure(&error))?;
        Ok(())
    }

    async fn create_device(
        &self,
        input: &PlatformSetupRunInput,
        progress: &PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        let sdk = self.detector.target_sdk_root();
        let api_level = Self::requested_api_level(input)?.unwrap_or(AndroidSetupDetector::DEFAULT_API_LEVEL);
        let Some(model) = Self::model(input) else {
            return Err(failed(PlatformSetupFailureClass::Unknown, "unknown device model"));
        };
        progress(PlatformSetupProgress::new(PlatformSetupPhase::Creating));
        let skin = self.skin_fetcher.fetch_skin(model.id, &sdk).await;
        // Without a request the device is Trail's default Pixel 9; with one it is named as asked
        // (else after the model). The writer makes the name unique among the AVDs there.
        let (name, display_name) = if input.is_add_device_request() {
            let display_name = input.device_name.clone().unwrap_or_else(|| model.name.to_owned());
            (AndroidDeviceModels::avd_identifier(&display_name), display_name)
        } else {
            (DEFAULT_DEVICE_NAME.to_owned(), DEFAULT_DISPLAY_NAME.to_owned())
        };
        let image_version = self
            .detector
            .installed_image(&sdk, api_level)
            .ok_or_else(|| failed(PlatformSetupFailureClass::Tool, "system image missing at device creation"))?;
        let spec = AndroidAVDSpec {
            name,
            display_name,
            image_version,
            tag: AndroidSetupDetector::IMAGE_TAG.to_owned(),
            abi: self.detector.host.image_abi().to_owned(),
            profile_id: model.id.to_owned(),
            screen_width: model.screen_width,
            screen_height: model.screen_height,
            density: model.density,
            ram_mb: 4096,
            data_partition: "6G".to_owned(),
            skin_path: skin,
        };
        let created = self.avd_writer.write(&spec).map_err(|error| avd_failure(&error))?;
        self.catalog_changes.notify_all();
        LOG.debug("AVD created", &[("name", LogValue::private(created)), ("api", LogValue::public(api_level))]);
        Ok(())
    }

    /// Records the license of `package` when the caller accepted it and the SDK does not have it
    /// yet.
    fn accept_license(
        &self,
        package: &AndroidRepositoryPackage,
        component: AndroidSetupComponent,
        input: &PlatformSetupRunInput,
        sdk: &Path,
    ) -> Result<(), PlatformSetupRunFailure> {
        let id =
            package.license_id.clone().unwrap_or_else(|| component.fallback_license_id(self.detector.host).to_owned());
        if self.detector.license_store.is_accepted(&id, sdk) {
            return Ok(());
        }
        if !input.accepted_licenses.contains(&id) {
            LOG.debug("License not accepted for this run", &[("license", LogValue::private(&id))]);
            return Err(failed(PlatformSetupFailureClass::Unknown, format!("license {id} not accepted")));
        }
        self.detector.license_store.accept(&[id], sdk).map_err(|error| license_failure(&error))
    }
}

#[async_trait]
impl PlatformSetupProvider for AndroidPlatformSetupProvider {
    fn platform(&self) -> DevicePlatform {
        DevicePlatform::Android
    }

    async fn detect(&self) -> PlatformSetupEntry {
        self.detector.detect(None, None, false).await
    }

    /// A model, an API level or a name is an add-device request: the plan is that combination's
    /// packages and always one `createDevice`, even when Android is ready. A model Trail does not
    /// know has no plan (the service then answers "nothing to set up" with the entry's status).
    async fn detect_requested(&self, requested: &PlatformSetupRunInput) -> TrailResult<PlatformSetupEntry> {
        let api_level = Self::requested_api_level(requested)?;
        // Only adb (`platform-tools`) was asked for: the plan holds that package alone.
        if requested.components.iter().any(|component| component == "platform-tools") {
            return Ok(self.detector.detect(api_level, None, true).await);
        }
        if !requested.is_add_device_request() {
            return Ok(self.detector.detect(api_level, None, false).await);
        }
        let level = api_level.unwrap_or(AndroidSetupDetector::DEFAULT_API_LEVEL);
        let Some(model) = Self::model(requested) else {
            let asked = requested.device_type_id.as_deref().unwrap_or_default();
            LOG.debug("Requested model is not one Trail creates", &[("model", LogValue::private(asked))]);
            let mut entry = self.detector.detect(Some(level), None, false).await;
            entry.plan = Vec::new();
            entry.licenses = Vec::new();
            entry.status = PlatformSetupStatus::NeedsAction;
            entry.reason = Some(PlatformSetupReason::DeviceMissing);
            return Ok(entry);
        };
        let adding = AndroidAddDevice { model, name: requested.device_name.clone() };
        let manifest = self.detector.manifest.manifest().await;
        let entry = self.detector.detect_with_manifest(Some(level), Some(&adding), false, manifest.as_ref()).await;
        // A failed repository lookup leaves download sizes unknown. Only a loaded catalog
        // can rule out an image that isn't already on disk.
        if let Some(manifest) = manifest.as_ref()
            && !entry.system.as_ref().is_some_and(|system| system.installed)
            && self.detector.available_image(manifest, level).is_none()
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!(
                    "Android API {level} is unavailable. Run `trail setup catalog android` to see available API levels."
                ),
            )
            .detail("platform", "android")
            .detail("api", level.to_string()));
        }
        Ok(entry)
    }

    /// Signals when names change in the SDK, in the system-image folder that matters, in the AVD
    /// folder and in the folders adb is looked up in (a `brew install`/`uninstall` of the cask).
    fn changes(&self) -> EventStream<()> {
        let sdk = self.detector.target_sdk_root();
        let images = sdk.join("system-images");
        let mut targets = vec![sdk, images.clone(), self.detector.avd_home.clone()];
        for version in ImageVersion::candidates(AndroidSetupDetector::DEFAULT_API_LEVEL) {
            targets.push(images.join(format!("android-{version}")).join(AndroidSetupDetector::IMAGE_TAG));
        }
        targets.extend((self.adb_watch_folders)());
        watch_names(targets, self.clock.clone())
    }

    async fn run(
        &self,
        step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        // A failed or cancelled step ends the job's bar.
        let ends_job = OnDrop::new(|| self.reset_aggregate());
        match step {
            PlatformSetupStepKind::Download => self.download(&input, &progress).await?,
            PlatformSetupStepKind::Install => self.install(&input, &progress).await?,
            PlatformSetupStepKind::Remove => {
                return Err(trail_device::PlatformSetupRunError::failed(
                    trail_device::PlatformSetupFailureClass::Tool,
                    "This platform does not support removal.",
                )
                .into());
            }
            PlatformSetupStepKind::CreateDevice => self.create_device(&input, &progress).await?,
        }
        if step != PlatformSetupStepKind::CreateDevice {
            ends_job.disarm();
        }
        Ok(())
    }

    async fn license_text(&self, id: &str) -> TrailResult<String> {
        match self.load_manifest().await {
            Ok(mut manifest) => {
                if let Some(text) = manifest.licenses.remove(id) {
                    return Ok(text);
                }
            }
            Err(error) => LOG.debug(
                "License text unavailable",
                &[("license", LogValue::private(id)), ("error", LogValue::error(&error))],
            ),
        }
        Err(TrailError::new(TrailErrorCode::TargetNotFound, "This platform has no license with that id.")
            .detail("reason", "not_listed")
            .detail("platform", DevicePlatform::Android.as_str())
            .detail("id", id))
    }

    /// Removes Trail's own leftovers in `<sdk>/.temp` (`trail-*.zip.part` partial downloads, `x-*`
    /// extraction folders) and nothing else, so the SDK and anything another tool keeps in `.temp`
    /// stay as they were.
    async fn discard_partial_work(&self) {
        let temp = self.detector.target_sdk_root().join(".temp");
        let entries = match std::fs::read_dir(&temp) {
            Ok(entries) => entries,
            Err(error) => {
                LOG.debug(
                    "Nothing to discard: the temp folder could not be listed",
                    &[("error", LogValue::error(&error))],
                );
                return;
            }
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if is_trail_leftover(&name) {
                files::remove_logged(&entry.path(), &LOG, "Partial work could not be discarded", "partial work");
                if !entry.path().exists() {
                    LOG.debug("Discarded partial work", &[("name", LogValue::private(&name))]);
                }
            }
        }
    }

    async fn free_disk_bytes(&self) -> Option<i64> {
        self.detector.free_disk_bytes_on_target_volume()
    }

    async fn run_ended(&self) {
        self.reset_aggregate();
    }

    fn supported_components(&self) -> Vec<String> {
        vec![AndroidSetupComponent::PlatformTools.package_path(self.detector.host)]
    }
}

fn is_trail_leftover(name: &str) -> bool {
    (name.starts_with("trail-") && (name.ends_with(".zip.part") || name.ends_with(".zip"))) || name.starts_with("x-")
}

/// The file stem of the zip a download of this package revision leaves in `<sdk>/.temp`.
fn zip_stem(package: &str, revision: AndroidRepositoryRevision) -> String {
    format!("trail-{}-{revision}", sanitize(package))
}

fn failed(class: PlatformSetupFailureClass, detail: impl Into<String>) -> PlatformSetupRunFailure {
    PlatformSetupRunError::failed(class, detail).into()
}

fn missing_package() -> PlatformSetupRunFailure {
    failed(PlatformSetupFailureClass::Server, "package not in the repository manifest")
}

/// A helper error under the contract's failure class of the same name.
fn classified(class_name: &str, detail: impl std::fmt::Display) -> PlatformSetupRunFailure {
    let class = PlatformSetupFailureClass::ALL
        .iter()
        .copied()
        .find(|class| class.as_str() == class_name)
        .unwrap_or(PlatformSetupFailureClass::Unknown);
    failed(class, detail.to_string())
}

fn download_failure(error: &AndroidPackageDownloadError) -> PlatformSetupRunFailure {
    classified(error.failure_class_name(), error)
}

fn install_failure(error: &AndroidPackageInstallError) -> PlatformSetupRunFailure {
    classified(error.failure_class_name(), error)
}

fn license_failure(error: &AndroidLicenseError) -> PlatformSetupRunFailure {
    classified(error.failure_class_name(), error)
}

fn avd_failure(error: &AndroidAVDWriteError) -> PlatformSetupRunFailure {
    classified(error.failure_class_name(), error)
}

fn manifest_failure(error: &AndroidRepositoryManifestError) -> PlatformSetupRunFailure {
    match error {
        AndroidRepositoryManifestError::MalformedXml(_) => classified("unknown", error),
        AndroidRepositoryManifestError::NoCachedManifest(_) => classified("network", error),
        AndroidRepositoryManifestError::Fetch(fetch) => classified(fetch.failure_class_name(), error),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn class(failure: PlatformSetupRunFailure) -> Option<PlatformSetupFailureClass> {
        match failure {
            PlatformSetupRunFailure::Step(error) => Some(error.failure_class()),
            PlatformSetupRunFailure::Trail(_) => None,
        }
    }

    #[test]
    fn a_cancel_discards_finished_and_partial_trail_zips_and_extraction_folders_only() {
        assert!(is_trail_leftover("trail-emulator-37.0.1.zip"));
        assert!(is_trail_leftover("trail-emulator-37.0.1.zip.part"));
        assert!(is_trail_leftover("x-abc"));
        assert!(!is_trail_leftover("other-tool.zip"));
    }

    #[test]
    fn helper_errors_map_to_their_failure_class() {
        use PlatformSetupFailureClass as Class;
        let download = |error| class(download_failure(&error));
        assert_eq!(download(AndroidPackageDownloadError::Timeout), Some(Class::Timeout));
        assert_eq!(download(AndroidPackageDownloadError::Server { status_code: 503 }), Some(Class::Server));
        assert_eq!(download(AndroidPackageDownloadError::Disk { detail: String::new() }), Some(Class::Disk));
        let install = |error| class(install_failure(&error));
        assert_eq!(install(AndroidPackageInstallError::Tool { detail: String::new() }), Some(Class::Tool));
        assert_eq!(install(AndroidPackageInstallError::Integrity { reason: String::new() }), Some(Class::Integrity));
        let manifest = AndroidRepositoryManifestError::NoCachedManifest("x".to_owned());
        assert_eq!(class(manifest_failure(&manifest)), Some(Class::Network));
    }
}
