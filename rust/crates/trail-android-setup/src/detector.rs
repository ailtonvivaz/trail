//! What the Android setup still has to do.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use futures_util::future::BoxFuture;
use trail_android::emulator::avd;
use trail_base::DevicePlatform;
use trail_device::{
    PlatformComponentFact, PlatformDeviceFact, PlatformSetupBlock, PlatformSetupCatalog, PlatformSetupEntry,
    PlatformSetupLicense, PlatformSetupModel, PlatformSetupReason, PlatformSetupStatus, PlatformSetupStep,
    PlatformSetupStepKind, PlatformSetupSystem, PlatformSystemFact, PlatformToolchainFact,
};
use trail_logging::{Area, LogValue, Logger};

use crate::api_level::{self, ImageVersion};
use crate::avd_writer::AndroidAVDWriter;
use crate::device_models::{AndroidDeviceModel, AndroidDeviceModels};
use crate::disk::system_free_disk_bytes;
use crate::installer::AndroidSourceProperties;
use crate::license_store::AndroidLicenseStore;
use crate::manifest::{
    AndroidRepositoryHost, AndroidRepositoryManifest, AndroidRepositoryPackage, AndroidRepositoryRevision,
};

static LOG: Logger = Logger::new(Area::Android, "setup.detector");

/// One piece of the Android setup: an SDK package Trail installs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidSetupComponent {
    PlatformTools,
    Emulator,
    SystemImage { version: ImageVersion },
}

impl AndroidSetupComponent {
    pub fn package_path(self, host: AndroidRepositoryHost) -> String {
        match self {
            Self::PlatformTools => "platform-tools".to_owned(),
            Self::Emulator => "emulator".to_owned(),
            Self::SystemImage { version } => {
                format!("system-images;android-{version};{};{}", AndroidSetupDetector::IMAGE_TAG, host.image_abi())
            }
        }
    }

    pub fn from_package_path(path: &str, host: AndroidRepositoryHost) -> Option<Self> {
        match path {
            "platform-tools" => Some(Self::PlatformTools),
            "emulator" => Some(Self::Emulator),
            _ => {
                let parts: Vec<&str> = path.split(';').collect();
                let [group, level, tag, abi] = parts.as_slice() else { return None };
                let version = ImageVersion::from_segment(level)?;
                (*group == "system-images" && *tag == AndroidSetupDetector::IMAGE_TAG && *abi == host.image_abi())
                    .then_some(Self::SystemImage { version })
            }
        }
    }

    /// The license the package falls under when the manifest is not available to say so.
    pub(crate) fn fallback_license_id(self, host: AndroidRepositoryHost) -> &'static str {
        match self {
            // Only Arm images come under the translation license.
            Self::SystemImage { .. } if host.image_abi().starts_with("arm") => "android-sdk-arm-dbt-license",
            _ => "android-sdk-license",
        }
    }

    /// Extracted size over download size, in tenths, as measured: the manifest does not carry the
    /// extracted size.
    fn extracted_factor_tenths(self) -> i64 {
        match self {
            Self::PlatformTools => 23,
            Self::Emulator => 29,
            Self::SystemImage { .. } => 23,
        }
    }
}

/// The adb the host already has outside the target SDK, as the setup sees it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidAdbPresence {
    /// No adb, or a loose one that does not run: setup downloads platform-tools.
    None,
    /// An adb in a real `platform-tools` folder (Homebrew cask, Google's zip, Android Studio).
    Revisioned { path: String, revision: String },
    /// A loose adb that runs (community build, manual copy): used as is, nothing downloaded.
    Loose { path: String },
}

/// One more device of `model`, whatever the platform's state: the plan holds what the system still
/// needs and always the `createDevice` step.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidAddDevice {
    pub model: AndroidDeviceModel,
    /// The name asked for; `None` names the device after the model.
    pub name: Option<String>,
}

/// Where the detector gets the repository manifest; `None` while unavailable (offline without a
/// cached copy).
#[async_trait]
pub trait ManifestSource: Send + Sync {
    async fn manifest(&self) -> Option<AndroidRepositoryManifest>;
}

pub type SdkRootSource = Arc<dyn Fn() -> Option<PathBuf> + Send + Sync>;
pub type FreeDiskSource = Arc<dyn Fn(&Path) -> Option<i64> + Send + Sync>;
pub type RunningEmulatorSource = Arc<dyn Fn() -> BoxFuture<'static, Option<String>> + Send + Sync>;
pub type AdbPresenceSource = Arc<dyn Fn() -> BoxFuture<'static, AndroidAdbPresence> + Send + Sync>;

/// Decides what the Android setup still has to do, from the SDK on disk, the repository manifest and
/// the AVD folder. Everything it reads is injected, so tests run on temp folders.
///
/// Reasons, in order: `tools_missing` (no `platform-tools` or `emulator`), `tools_outdated` (the
/// emulator is older than the system image requires), `runtime_missing` (the image),
/// `device_missing` (no usable AVD). The plan holds only what is missing, in install order.
#[derive(Clone)]
pub struct AndroidSetupDetector {
    /// The SDK the host resolves; `None` when there is none (setup then targets the default root).
    pub sdk_root: SdkRootSource,
    pub default_sdk_root: PathBuf,
    pub avd_home: PathBuf,
    pub manifest: Arc<dyn ManifestSource>,
    /// The id of an emulator that is running now, if any.
    pub running_emulator: RunningEmulatorSource,
    /// Free bytes on the volume of the given folder (or its nearest existing parent).
    pub free_disk_bytes: FreeDiskSource,
    pub license_store: AndroidLicenseStore,
    pub host: AndroidRepositoryHost,
    /// The adb the host resolves outside the SDK; platform-tools is downloaded only when this is
    /// `None` and the SDK has none.
    pub adb: AdbPresenceSource,
}

struct UsableAvd {
    name: String,
    profile: Option<String>,
    api_level: u32,
    image: PathBuf,
}

impl AndroidSetupDetector {
    pub const DEFAULT_API_LEVEL: u32 = 36;
    pub const IMAGE_TAG: &'static str = "google_apis";
    pub const PROFILE_ID: &'static str = "pixel_9";
    pub const PROFILE_NAME: &'static str = "Pixel 9";
    /// Free space that must remain on top of the peak.
    pub const DISK_MARGIN_BYTES: i64 = 2_000_000_000;
    /// The oldest API level the catalog offers.
    pub const MINIMUM_CATALOG_API_LEVEL: u32 = 26;

    pub fn new(
        sdk_root: SdkRootSource,
        default_sdk_root: impl Into<PathBuf>,
        avd_home: impl Into<PathBuf>,
        manifest: Arc<dyn ManifestSource>,
    ) -> Self {
        Self {
            sdk_root,
            default_sdk_root: default_sdk_root.into(),
            avd_home: avd_home.into(),
            manifest,
            running_emulator: Arc::new(|| Box::pin(async { None })),
            free_disk_bytes: Arc::new(system_free_disk_bytes),
            license_store: AndroidLicenseStore,
            host: AndroidRepositoryHost::current(),
            adb: Arc::new(|| Box::pin(async { AndroidAdbPresence::None })),
        }
    }

    /// The folder setup installs into: the resolved SDK, else the default location.
    pub fn target_sdk_root(&self) -> PathBuf {
        (self.sdk_root)().unwrap_or_else(|| self.default_sdk_root.clone())
    }

    /// Free bytes on the volume of the SDK setup installs into.
    pub fn free_disk_bytes_on_target_volume(&self) -> Option<i64> {
        (self.free_disk_bytes)(&self.target_sdk_root())
    }

    fn image_folder(&self, sdk: &Path, version: ImageVersion) -> PathBuf {
        sdk.join("system-images").join(format!("android-{version}")).join(Self::IMAGE_TAG).join(self.host.image_abi())
    }

    pub(crate) fn installed_image(&self, sdk: &Path, level: u32) -> Option<ImageVersion> {
        ImageVersion::candidates(level).into_iter().find(|&version| {
            let folder = self.image_folder(sdk, version);
            ["source.properties", "system.img"].iter().any(|name| folder.join(name).exists())
        })
    }

    pub(crate) fn available_image<'a>(
        &self,
        manifest: &'a AndroidRepositoryManifest,
        level: u32,
    ) -> Option<(ImageVersion, &'a AndroidRepositoryPackage)> {
        ImageVersion::candidates(level).into_iter().find_map(|version| {
            let component = AndroidSetupComponent::SystemImage { version };
            let package = manifest.latest(&component.package_path(self.host), self.host)?;
            Some((version, package))
        })
    }

    pub async fn detect(
        &self,
        requested_api_level: Option<u32>,
        adding: Option<&AndroidAddDevice>,
        adb_only: bool,
    ) -> PlatformSetupEntry {
        let manifest = self.manifest.manifest().await;
        self.detect_with_manifest(requested_api_level, adding, adb_only, manifest.as_ref()).await
    }

    pub(crate) async fn detect_with_manifest(
        &self,
        requested_api_level: Option<u32>,
        adding: Option<&AndroidAddDevice>,
        adb_only: bool,
        manifest: Option<&AndroidRepositoryManifest>,
    ) -> PlatformSetupEntry {
        let sdk = self.target_sdk_root();
        let exists = |relative: &str| sdk.join(relative).exists();
        let tools = sdk.join("platform-tools");
        let emulator_folder = sdk.join("emulator");

        let target_api_level = requested_api_level.unwrap_or(Self::DEFAULT_API_LEVEL);
        let sdk_has_tools =
            exists("platform-tools/source.properties") || tools.join(self.host.executable("adb")).exists();
        // Only Trail's own SDK adb is looked up when the SDK has none: one adb in use, never a
        // second download.
        let host_adb = if sdk_has_tools { AndroidAdbPresence::None } else { (self.adb)().await };
        let tools_installed = sdk_has_tools || host_adb != AndroidAdbPresence::None;
        let emulator_installed =
            exists("emulator/source.properties") || emulator_folder.join(self.host.executable("emulator")).exists();
        let avd = if adding.is_none() { self.usable_avd(requested_api_level, &sdk) } else { None };
        let effective_api_level = avd.as_ref().map_or(target_api_level, |avd| avd.api_level);
        let installed = self.installed_image(&sdk, effective_api_level);
        let effective_image_installed = avd.is_some() || installed.is_some();
        let version = installed
            .or_else(|| {
                manifest.and_then(|manifest| {
                    self.available_image(manifest, effective_api_level).map(|(version, _)| version)
                })
            })
            .unwrap_or(ImageVersion::base(effective_api_level));

        let mut tools_revision = revision(&tools.join("source.properties"));
        if tools_revision.is_none()
            && let AndroidAdbPresence::Revisioned { revision, .. } = &host_adb
        {
            tools_revision = Some(revision.clone());
        }
        let emulator_revision = revision(&emulator_folder.join("source.properties"));

        let image_component = AndroidSetupComponent::SystemImage { version };
        let image_properties = avd.as_ref().map_or_else(
            || self.image_folder(&sdk, version).join("source.properties"),
            |avd| avd.image.join("source.properties"),
        );
        let minimum = minimum_emulator(
            &image_properties,
            manifest.and_then(|manifest| manifest.latest(&image_component.package_path(self.host), self.host)),
        );
        let current = emulator_revision.as_deref().and_then(AndroidRepositoryRevision::parse);
        let emulator_outdated =
            emulator_installed && matches!((minimum, current), (Some(minimum), Some(current)) if current < minimum);

        // What the plan installs, in order.
        let mut components = Vec::new();
        if !tools_installed {
            components.push(AndroidSetupComponent::PlatformTools);
        }
        if !emulator_installed || emulator_outdated {
            components.push(AndroidSetupComponent::Emulator);
        }
        if !effective_image_installed {
            components.push(image_component);
        }

        let emulator_in_use = if emulator_outdated { (self.running_emulator)().await } else { None };

        // `adb_only`: the plan is platform-tools alone (no emulator, image or device); the entry's
        // status and reason keep describing the whole platform.
        if adb_only {
            components.retain(|component| *component == AndroidSetupComponent::PlatformTools);
        }
        let in_use = if adb_only { None } else { emulator_in_use };
        let mut plan = self.plan_steps(&components, manifest, &sdk, in_use.as_deref());
        if avd.is_none() && !adb_only {
            plan.push(PlatformSetupStep::new(PlatformSetupStepKind::CreateDevice));
        }

        let reason = if !tools_installed || !emulator_installed {
            Some(PlatformSetupReason::ToolsMissing)
        } else if emulator_outdated {
            Some(PlatformSetupReason::ToolsOutdated)
        } else if !effective_image_installed {
            Some(PlatformSetupReason::RuntimeMissing)
        } else if avd.is_none() {
            Some(PlatformSetupReason::DeviceMissing)
        } else {
            None
        };

        let text = |path: PathBuf| path.to_string_lossy().into_owned();
        // Where the adb in use is: the SDK's own, else the host's (Homebrew's, a loose one), else
        // none.
        let adb_path = if sdk_has_tools {
            Some(text(tools.join(self.host.executable("adb"))))
        } else {
            match &host_adb {
                AndroidAdbPresence::Revisioned { path, .. } | AndroidAdbPresence::Loose { path } => Some(path.clone()),
                AndroidAdbPresence::None => None,
            }
        };
        let components_facts = vec![
            PlatformComponentFact {
                distribution: None,
                id: "platform-tools".to_owned(),
                installed: tools_installed,
                version: tools_revision.clone(),
                path: adb_path.filter(|_| tools_installed),
            },
            PlatformComponentFact {
                distribution: None,
                id: "emulator".to_owned(),
                installed: emulator_installed,
                version: emulator_revision.clone(),
                path: emulator_installed.then(|| text(emulator_folder.join(self.host.executable("emulator")))),
            },
        ];

        let status = if reason.is_none() { PlatformSetupStatus::Ready } else { PlatformSetupStatus::NeedsAction };
        let mut entry = PlatformSetupEntry::new(DevicePlatform::Android, status);
        entry.reason = reason;
        entry.toolchain = Some(PlatformToolchainFact::new(
            "Android SDK",
            emulator_revision.or(tools_revision).unwrap_or_default(),
            Some(text(sdk.clone())),
        ));
        entry.system = Some(PlatformSystemFact {
            name: "Android".to_owned(),
            version: version_name(effective_api_level),
            build: Some(effective_api_level.to_string()),
            installed: effective_image_installed,
        });
        entry.licenses = self.pending_licenses(&components, manifest, &sdk);
        entry.catalog = Some(self.catalog(manifest, &sdk));
        entry.device = Some(match avd {
            Some(avd) => PlatformDeviceFact { name: avd.name, model_id: avd.profile, exists: true },
            None => self.planned_device(adding),
        });
        entry.plan = plan;
        entry.components = components_facts;
        entry
    }

    /// The device a plan would create: the default Pixel 9, or the requested model under the name
    /// the AVD writer will give it (made unique among the AVDs there).
    fn planned_device(&self, adding: Option<&AndroidAddDevice>) -> PlatformDeviceFact {
        let Some(adding) = adding else {
            return PlatformDeviceFact {
                name: Self::PROFILE_NAME.to_owned(),
                model_id: Some(Self::PROFILE_ID.to_owned()),
                exists: false,
            };
        };
        let requested = adding.name.as_deref().unwrap_or(adding.model.name);
        let (_, display_name) = AndroidAVDWriter::new(&self.avd_home)
            .available_name(&AndroidDeviceModels::avd_identifier(requested), requested);
        PlatformDeviceFact { name: display_name, model_id: Some(adding.model.id.to_owned()), exists: false }
    }

    /// The models Trail frames and the `google_apis` systems of API 26 and up for this host's ABI:
    /// those the manifest lists and those already in the SDK, newest first.
    fn catalog(&self, manifest: Option<&AndroidRepositoryManifest>, sdk: &Path) -> PlatformSetupCatalog {
        let mut levels: BTreeSet<u32> = manifest
            .into_iter()
            .flat_map(|manifest| &manifest.packages)
            .filter_map(|package| match AndroidSetupComponent::from_package_path(&package.path, self.host) {
                Some(AndroidSetupComponent::SystemImage { version }) => Some(version.level),
                _ => None,
            })
            .collect();
        let images = sdk.join("system-images");
        if images.exists() {
            match std::fs::read_dir(&images) {
                Ok(entries) => levels.extend(entries.flatten().filter_map(|entry| {
                    ImageVersion::from_segment(&entry.file_name().to_string_lossy()).map(|version| version.level)
                })),
                Err(error) => LOG.debug(
                    "System images folder unreadable",
                    &[("path", LogValue::private(images.display())), ("error", LogValue::error(&error))],
                ),
            }
        }
        let systems = levels
            .into_iter()
            .rev()
            .filter(|level| *level >= Self::MINIMUM_CATALOG_API_LEVEL)
            .filter_map(|level| {
                let installed = self.installed_image(sdk, level).is_some();
                let size = manifest
                    .and_then(|manifest| self.available_image(manifest, level))
                    .and_then(|(_, package)| package.archive(self.host.os, self.host.arch))
                    .map(|archive| archive.size_bytes);
                if !installed && size.is_none() {
                    return None;
                }
                let mut system = PlatformSetupSystem::new(version_name(level), installed);
                system.build = Some(level.to_string());
                system.download_bytes = size.filter(|_| !installed);
                Some(system)
            })
            .collect();
        let models = AndroidDeviceModels::ALL
            .iter()
            .map(|model| PlatformSetupModel { id: model.id.to_owned(), name: model.name.to_owned() })
            .collect();
        PlatformSetupCatalog { models, systems }
    }

    fn plan_steps(
        &self,
        components: &[AndroidSetupComponent],
        manifest: Option<&AndroidRepositoryManifest>,
        sdk: &Path,
        emulator_in_use: Option<&str>,
    ) -> Vec<PlatformSetupStep> {
        let free = (self.free_disk_bytes)(sdk);
        let mut extracted_so_far: i64 = 0;
        let mut steps = Vec::new();
        for &component in components {
            let path = component.package_path(self.host);
            let size = manifest
                .and_then(|manifest| manifest.latest(&path, self.host))
                .and_then(|package| package.archive(self.host.os, self.host.arch))
                .map(|archive| archive.size_bytes);
            let peak = size.map(|size| {
                let extracted = size.saturating_mul(component.extracted_factor_tenths()) / 10;
                let peak =
                    [size, extracted, Self::DISK_MARGIN_BYTES].into_iter().fold(extracted_so_far, i64::saturating_add);
                extracted_so_far = extracted_so_far.saturating_add(extracted);
                peak
            });
            let block = match (component, emulator_in_use, peak, free) {
                (AndroidSetupComponent::Emulator, Some(running), ..) => {
                    Some(PlatformSetupBlock::DeviceInUse { device_id: running.to_owned() })
                }
                (_, _, Some(peak), Some(free)) if free < peak => {
                    Some(PlatformSetupBlock::InsufficientDisk { need_bytes: peak, free_bytes: free })
                }
                _ => None,
            };
            for kind in [PlatformSetupStepKind::Download, PlatformSetupStepKind::Install] {
                let mut step = PlatformSetupStep::new(kind);
                step.download_bytes = size.filter(|_| kind == PlatformSetupStepKind::Download);
                step.peak_disk_bytes = peak;
                step.blocked_by = block.clone();
                step.component = Some(path.clone());
                steps.push(step);
            }
        }
        steps
    }

    /// The licenses the planned packages fall under that are not accepted yet, first use first.
    fn pending_licenses(
        &self,
        components: &[AndroidSetupComponent],
        manifest: Option<&AndroidRepositoryManifest>,
        sdk: &Path,
    ) -> Vec<PlatformSetupLicense> {
        let mut ids: Vec<String> = Vec::new();
        for &component in components {
            let declared = manifest
                .and_then(|manifest| manifest.latest(&component.package_path(self.host), self.host))
                .and_then(|package| package.license_id.clone());
            let id = declared.unwrap_or_else(|| component.fallback_license_id(self.host).to_owned());
            if !ids.contains(&id) {
                ids.push(id);
            }
        }
        ids.into_iter()
            .filter(|id| !self.license_store.is_accepted(id, sdk))
            .map(|id| PlatformSetupLicense { id, accepted: false })
            .collect()
    }

    /// An AVD with its `.ini`, its `config.ini` and the image folder `image.sysdir.1` names.
    /// Matches `matching_api_level` when asked for a specific API, else any API Trail supports,
    /// preferring the newest.
    fn usable_avd(&self, matching_api_level: Option<u32>, sdk: &Path) -> Option<UsableAvd> {
        if !self.avd_home.exists() {
            return None;
        }
        let listed = std::fs::read_dir(&self.avd_home).and_then(Iterator::collect::<std::io::Result<Vec<_>>>);
        let mut entries: Vec<String> = match listed {
            Ok(entries) => entries.iter().map(|entry| entry.file_name().to_string_lossy().into_owned()).collect(),
            Err(error) => {
                LOG.debug(
                    "AVD folder unreadable",
                    &[("path", LogValue::private(self.avd_home.display())), ("error", LogValue::error(&error))],
                );
                return None;
            }
        };
        entries.sort();
        let skipped = |message: &'static str, name: &str| LOG.debug(message, &[("name", LogValue::private(name))]);
        let mut best: Option<UsableAvd> = None;
        for entry in &entries {
            let Some(name) = entry.strip_suffix(".ini") else { continue };
            let config = avd::avd_folder(name, &self.avd_home).join("config.ini");
            let Ok(text) = std::fs::read_to_string(config) else {
                skipped("AVD skipped (no config.ini)", name);
                continue;
            };
            let mut values = AndroidSourceProperties::parse(&text).values;
            let Some(system_directory) = values.remove("image.sysdir.1").filter(|value| !value.is_empty()) else {
                skipped("AVD skipped (no image.sysdir.1)", name);
                continue;
            };
            let image = sdk.join(system_directory);
            if !image.exists() {
                skipped("AVD skipped (image folder missing)", name);
                continue;
            }
            let Some(api_level) = avd_api_level(&image, &text, &self.avd_home.join(entry)) else {
                skipped("AVD skipped (unknown API level)", name);
                continue;
            };
            if let Some(matching) = matching_api_level {
                if api_level != matching {
                    continue;
                }
            } else if api_level < Self::MINIMUM_CATALOG_API_LEVEL {
                LOG.debug(
                    "AVD skipped (below minimum API level)",
                    &[("name", LogValue::private(name)), ("apiLevel", LogValue::public(api_level))],
                );
                continue;
            }
            if best.as_ref().is_some_and(|current| current.api_level >= api_level) {
                continue;
            }
            best =
                Some(UsableAvd { name: name.to_owned(), profile: values.remove("hw.device.name"), api_level, image });
        }
        best
    }
}

/// `16` for API 36, `API 37` for one without a known marketing version.
fn version_name(api_level: u32) -> String {
    api_level::marketing_version(api_level).map_or_else(|| format!("API {api_level}"), str::to_owned)
}

fn read_properties(path: &Path, unreadable: &'static str) -> Option<AndroidSourceProperties> {
    if !path.exists() {
        return None;
    }
    AndroidSourceProperties::read(path)
        .inspect_err(|error| {
            LOG.debug(unreadable, &[("path", LogValue::private(path.display())), ("error", LogValue::error(error))]);
        })
        .ok()
}

fn revision(source_properties: &Path) -> Option<String> {
    read_properties(source_properties, "Package revision unreadable")?.revision().map(str::to_owned)
}

/// The emulator the image needs: the installed image's `Pkg.Dependencies`, else the manifest's.
fn minimum_emulator(
    image_properties: &Path,
    image_package: Option<&AndroidRepositoryPackage>,
) -> Option<AndroidRepositoryRevision> {
    let installed = read_properties(image_properties, "Image dependencies unreadable").and_then(|properties| {
        let required = properties.dependencies().into_iter().find(|dependency| dependency.path == "emulator")?;
        AndroidRepositoryRevision::parse(&required.revision?)
    });
    installed
        .or_else(|| image_package?.dependencies.iter().find(|dependency| dependency.path == "emulator")?.min_revision)
}

fn avd_api_level(image: &Path, config: &str, pointer: &Path) -> Option<u32> {
    let declared = read_properties(&image.join("source.properties"), "AVD image properties unreadable")
        .and_then(|properties| properties.values.get("AndroidVersion.ApiLevel")?.parse().ok());
    declared
        .or_else(|| image.components().find_map(|part| api_level::leading(&part.as_os_str().to_string_lossy())))
        .or_else(|| avd::api_level(config))
        .or_else(|| {
            let text = std::fs::read_to_string(pointer)
                .inspect_err(|error| {
                    LOG.debug(
                        "AVD pointer .ini unreadable",
                        &[("path", LogValue::private(pointer.display())), ("error", LogValue::error(error))],
                    );
                })
                .ok()?;
            avd::api_level(&text)
        })
}
