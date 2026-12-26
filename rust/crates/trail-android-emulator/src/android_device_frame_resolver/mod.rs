//! Read-only, session-adjacent resolution of the physical shell an Android AVD declares.

mod image_metadata;
mod skin_layout;
#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, HashMap};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use sha2::{Digest, Sha256};
use trail_android::log::DEVICE_FRAME as LOG;
use trail_base::TrailError;
use trail_logging::LogValue;
use trail_runtime::{
    DeviceFrameCornerRadii, DeviceFrameLayer, DeviceFrameLayerRole, DeviceFrameMaskPolarity, DevicePosture,
    PlatformDeviceFrame, PlatformDeviceFrameFields, ScreenDisplay, ScreenGeometry, ScreenOrientation, ScreenPixelSize,
    ScreenRect, device_frame_limits,
};

use self::image_metadata::AndroidFrameImageMetadata;
use self::skin_layout::{AndroidAVDSkinLayout, AndroidSkinLayoutSelection};
use crate::AndroidAVDHome;
use crate::android_avd_skin_inspector::AndroidAVDSkinInspector;
use crate::device_art::{AndroidDeviceArtManifest, AndroidDeviceArtStore};
use crate::files::standardized;
use crate::text::{lines, trim_horizontal};

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole, so a panic elsewhere cannot corrupt it.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The pieces of `text` between `separator`s, empty ones left out.
fn pieces(text: &str, separator: char) -> impl DoubleEndedIterator<Item = &str> {
    text.split(separator).filter(|piece| !piece.is_empty())
}

/// Read-only, session-adjacent resolution of the physical shell used by an Android AVD.
///
/// The resolver intentionally owns no Runner, ADB, gRPC, or stream resource. The AVD skin is
/// host metadata, so resolving it stays finite and independent from the H.264 media queue.
#[async_trait]
pub trait AndroidDeviceFrameResolving: Send + Sync {
    async fn resolve_device_frame(
        &self,
        avd_name: &str,
        screen_geometry: &ScreenGeometry,
    ) -> Option<PlatformDeviceFrame>;

    /// The AVD's configured portrait panel (`hw.lcd.*`), readable while the emulator is stopped.
    async fn natural_screen_geometry(&self, _avd_name: &str) -> Option<ScreenGeometry> {
        None
    }

    /// Drops what was resolved for the AVD, after its `config.ini` was rewritten.
    async fn invalidate_device_frame(&self, _avd_name: &str) {}
}

/// Minimal async filesystem seam. It keeps the parser/geometry tests hermetic and makes the
/// production resolver strictly read-only.
#[async_trait]
pub trait AndroidDeviceFrameFileSystem: Send + Sync {
    async fn read_file(&self, path: &Path, maximum_bytes: usize) -> io::Result<Vec<u8>>;
}

/// The host's files: a regular file (a link is not one) of at most `maximum_bytes`. A read is
/// bounded and local, so it runs in place.
#[derive(Debug, Clone, Copy, Default)]
pub struct LocalAndroidDeviceFrameFileSystem;

#[async_trait]
impl AndroidDeviceFrameFileSystem for LocalAndroidDeviceFrameFileSystem {
    async fn read_file(&self, path: &Path, maximum_bytes: usize) -> io::Result<Vec<u8>> {
        let metadata = std::fs::symlink_metadata(path)?;
        if !metadata.is_file() {
            return Err(io::Error::other(AndroidDeviceFrameResolutionError::NotARegularFile));
        }
        let byte_count = usize::try_from(metadata.len()).unwrap_or(usize::MAX);
        if byte_count > maximum_bytes {
            return Err(io::Error::other(AndroidDeviceFrameResolutionError::FileTooLarge {
                actual_bytes: byte_count,
                maximum_bytes,
            }));
        }
        let data = std::fs::read(path)?;
        if data.len() > maximum_bytes {
            return Err(io::Error::other(AndroidDeviceFrameResolutionError::FileTooLarge {
                actual_bytes: data.len(),
                maximum_bytes,
            }));
        }
        Ok(data)
    }
}

/// Receives each resolution event with its context, sorted by key.
pub type AndroidDeviceFrameDebugLog = Arc<dyn Fn(&'static str, &BTreeMap<&'static str, String>) + Send + Sync>;

fn context<const N: usize>(pairs: [(&'static str, String); N]) -> BTreeMap<&'static str, String> {
    BTreeMap::from(pairs)
}

/// What an [`AndroidAVDDeviceFrameResolver`] reads from; each absent part takes its default.
#[derive(Default)]
pub struct AndroidAVDDeviceFrameResolverOptions {
    /// The AVD home; the process's own by default.
    pub avd_directory: Option<PathBuf>,
    /// SDK roots a relative `skin.path` resolves against, as the Emulator does.
    pub sdk_roots: Option<Vec<PathBuf>>,
    pub file_system: Option<Arc<dyn AndroidDeviceFrameFileSystem>>,
    /// Android Studio's art downloaded on demand when the hardware profile's skin is not on this
    /// host; `None` = local skins only.
    pub art_store: Option<Arc<AndroidDeviceArtStore>>,
    pub debug_log: Option<AndroidDeviceFrameDebugLog>,
}

struct ResolverInputs {
    avd_directory: PathBuf,
    sdk_roots: Vec<PathBuf>,
    file_system: Arc<dyn AndroidDeviceFrameFileSystem>,
    art_store: Option<Arc<AndroidDeviceArtStore>>,
    debug_log: AndroidDeviceFrameDebugLog,
}

impl ResolverInputs {
    fn log<const N: usize>(&self, event: &'static str, pairs: [(&'static str, String); N]) {
        (self.debug_log)(event, &context(pairs));
    }
}

type PendingSkin = Shared<BoxFuture<'static, Option<Arc<AndroidResolvedAVDSkin>>>>;

#[derive(Default)]
struct ResolverState {
    cached_skins: HashMap<AndroidAVDSkinCacheKey, Arc<AndroidResolvedAVDSkin>>,
    pending_skins: HashMap<AndroidAVDSkinCacheKey, PendingSkin>,
    /// Bumped by `invalidate_device_frame`; a resolution started under an older count is not
    /// cached.
    invalidations: HashMap<String, u64>,
}

/// Resolves the standard Android Emulator AVD skin declaration:
/// `<avd>.avd/config.ini` → `skin.path` → `layout` + artwork for the current orientation.
///
/// Successful skins are memoized by AVD name. The cached value deliberately excludes the live
/// `ScreenGeometry`; every response is rebuilt with geometry read from the current authenticated
/// Runner connection so a stale stream epoch cannot be reported as current frame metadata.
pub struct AndroidAVDDeviceFrameResolver {
    inputs: Arc<ResolverInputs>,
    state: Arc<Mutex<ResolverState>>,
}

impl Default for AndroidAVDDeviceFrameResolver {
    fn default() -> Self {
        Self::new(AndroidAVDDeviceFrameResolverOptions::default())
    }
}

pub(crate) const MAXIMUM_MANIFEST_BYTES: usize = 1024 * 1024;

impl AndroidAVDDeviceFrameResolver {
    pub fn new(options: AndroidAVDDeviceFrameResolverOptions) -> Self {
        let avd_directory = standardized(&options.avd_directory.unwrap_or_else(AndroidAVDHome::directory));
        let sdk_roots = options.sdk_roots.unwrap_or_else(Self::default_sdk_roots);
        let inputs = ResolverInputs {
            avd_directory,
            sdk_roots: sdk_roots.iter().map(|root| standardized(root)).collect(),
            file_system: options.file_system.unwrap_or_else(|| Arc::new(LocalAndroidDeviceFrameFileSystem)),
            art_store: options.art_store,
            debug_log: options.debug_log.unwrap_or_else(|| Arc::new(Self::default_debug_log)),
        };
        Self { inputs: Arc::new(inputs), state: Arc::default() }
    }

    /// `ANDROID_HOME`, `ANDROID_SDK_ROOT`, then the SDK the Dock app finds without either, for this
    /// process's environment and home.
    pub fn default_sdk_roots() -> Vec<PathBuf> {
        Self::default_sdk_roots_in(&|key| std::env::var(key).ok(), &trail_host::paths::user_home().unwrap_or_default())
    }

    /// `ANDROID_HOME`, `ANDROID_SDK_ROOT`, then the SDK the Dock app finds without either.
    pub fn default_sdk_roots_in(environment: &dyn Fn(&str) -> Option<String>, home_directory: &Path) -> Vec<PathBuf> {
        let mut roots: Vec<PathBuf> = Vec::new();
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let Some(value) = environment(key).filter(|value| !value.is_empty()) {
                roots.push(PathBuf::from(value));
            }
        }
        roots.push(home_directory.join("Library").join("Android").join("sdk"));
        let mut seen = std::collections::HashSet::new();
        roots.retain(|root| seen.insert(standardized(root)));
        roots
    }

    /// The posture a foldable AVD boots in: its hinge's default angle against its posture
    /// definitions' closed range (`0-30` on the Pixel folds); `None` for an AVD without a hinge.
    pub(crate) fn default_posture(config: &AndroidAVDConfig) -> Option<DevicePosture> {
        if config.value("hw.sensor.hinge")?.to_lowercase() != "yes" {
            return None;
        }
        let angle = config
            .value("hw.sensor.hinge.defaults")
            .and_then(|defaults| trim_horizontal(pieces(defaults, ',').next().unwrap_or("")).parse::<f64>().ok())
            .unwrap_or(180.0);
        let closed_upper_bound = config
            .value("hw.sensor.hinge_angles_posture_definitions")
            .and_then(|definitions| pieces(definitions, ',').next())
            .and_then(|closed| pieces(closed, '-').next_back())
            .and_then(|bound| trim_horizontal(bound).parse::<f64>().ok())
            .unwrap_or(30.0);
        Some(if angle <= closed_upper_bound { DevicePosture::Folded } else { DevicePosture::Unfolded })
    }

    /// The AVD's folder as `<avd_directory>/<name>.ini` declares it (`path=`, else `path.rel=`
    /// against the directory above `avd/`), read through the file seam: a declared folder counts
    /// only when its `config.ini` reads; `<avd_directory>/<name>.avd` otherwise.
    pub(crate) async fn avd_folder(
        name: &str,
        avd_directory: &Path,
        file_system: &dyn AndroidDeviceFrameFileSystem,
    ) -> PathBuf {
        let fallback = standardized(&avd_directory.join(format!("{name}.avd")));
        let ini_path = avd_directory.join(format!("{name}.ini"));
        let config = match file_system.read_file(&ini_path, MAXIMUM_MANIFEST_BYTES).await {
            Ok(data) => AndroidAVDConfig::parse(&data).map_err(FrameFailure::from),
            Err(error) => Err(FrameFailure::from(error)),
        };
        let config = match config {
            Ok(config) => config,
            Err(error) => {
                // Usual for an AVD without its `.ini` beside it (tests, hand-made AVDs).
                LOG.debug("AVD ini unreadable; using <name>.avd", &[("error", LogValue::error(&error))]);
                return fallback;
            }
        };
        for candidate in Self::folders_declared_by(&config, avd_directory) {
            match file_system.read_file(&candidate.join("config.ini"), MAXIMUM_MANIFEST_BYTES).await {
                Ok(_) => return candidate,
                Err(error) => LOG.debug(
                    "Declared AVD folder has no readable config.ini; trying the next",
                    &[("error", LogValue::error(&error))],
                ),
            }
        }
        fallback
    }

    /// `path=` then `path.rel=`, in the Emulator's order; existence is the caller's to check.
    fn folders_declared_by(ini: &AndroidAVDConfig, avd_directory: &Path) -> Vec<PathBuf> {
        let mut folders = Vec::new();
        if let Some(path) = ini.value("path")
            && Path::new(path).has_root()
        {
            folders.push(standardized(Path::new(path)));
        }
        if let Some(relative) = ini.value("path.rel")
            && !relative.is_empty()
            && !Path::new(relative).has_root()
        {
            folders.push(standardized(&avd_directory.parent().unwrap_or(avd_directory).join(relative)));
        }
        folders
    }

    fn natural_geometry(config: &AndroidAVDConfig) -> Result<Option<ScreenGeometry>, TrailError> {
        let integer = |key: &str| config.value(key).and_then(|value| value.parse::<i64>().ok());
        let (Some(width), Some(height), Some(density)) = (
            integer("hw.lcd.width"),
            integer("hw.lcd.height"),
            config.value("hw.lcd.density").and_then(|value| value.parse::<f64>().ok()),
        ) else {
            return Ok(None);
        };
        if !(width > 0 && height > 0 && density > 0.0) {
            return Ok(None);
        }
        // Android's baseline density is 160 dpi.
        let scale = density / 160.0;
        // A foldable has no posture while stopped: it shows the one it boots in, the AVD's own
        // `hw.sensor.hinge.defaults` (180, open, on every Pixel fold), so a stopped fold keeps its
        // frame instead of none. Open is the inner panel (`hw.lcd`, as the Emulator lays it out),
        // folded the cover (`hw.displayRegion.0.1`).
        if let Some(posture) = Self::default_posture(config) {
            let cover = (integer("hw.displayRegion.0.1.width"), integer("hw.displayRegion.0.1.height"));
            let size = match (posture, cover) {
                (DevicePosture::Folded, (Some(cover_width), Some(cover_height)))
                    if cover_width > 0 && cover_height > 0 =>
                {
                    (cover_width, cover_height)
                }
                _ => (width, height),
            };
            let pixel_size = ScreenPixelSize::new(size.0, size.1)?;
            return Ok(Some(ScreenGeometry::new(
                ScreenRect::new(0.0, 0.0, size.0 as f64 / scale, size.1 as f64 / scale)?,
                Some(pixel_size),
                scale,
                None,
                Some(ScreenDisplay::new(0, 2, Some(posture), pixel_size, 0)?),
                None,
            )?));
        }
        // `hw.lcd` is the panel in its natural orientation, as the Emulator lays it out: a phone's
        // is portrait (1080×2400), a tablet's landscape (Pixel Tablet 2560×1600, whose skin
        // declares only a landscape layout).
        Ok(Some(ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, width as f64 / scale, height as f64 / scale)?,
            Some(ScreenPixelSize::new(width, height)?),
            scale,
            None,
            None,
            None,
        )?))
    }

    async fn skin(
        &self,
        avd_name: &str,
        orientation: ScreenOrientation,
        posture: Option<DevicePosture>,
    ) -> Option<Arc<AndroidResolvedAVDSkin>> {
        let key = AndroidAVDSkinCacheKey { avd_name: avd_name.to_owned(), orientation, posture };
        let pending = {
            let mut state = locked(&self.state);
            if let Some(cached) = state.cached_skins.get(&key) {
                return Some(cached.clone());
            }
            if let Some(pending) = state.pending_skins.get(&key) {
                pending.clone()
            } else {
                let invalidation = state.invalidations.get(avd_name).copied().unwrap_or(0);
                // The load runs to its end in its own task, also when every caller is gone, and
                // records its result unless the AVD was invalidated meanwhile. It captures only
                // immutable inputs and coalesces concurrent frame requests for one AVD.
                let task = tokio::spawn({
                    let (inputs, shared, key) = (self.inputs.clone(), self.state.clone(), key.clone());
                    async move {
                        let resolved = Self::load_skin(&key, &inputs).await;
                        {
                            let mut state = locked(&shared);
                            if state.invalidations.get(&key.avd_name).copied().unwrap_or(0) == invalidation {
                                state.pending_skins.remove(&key);
                                if let Some(resolved) = &resolved {
                                    state.cached_skins.insert(key, resolved.clone());
                                }
                                return resolved;
                            }
                        }
                        inputs.log("android_device_frame_resolution_superseded", [("avd", key.avd_name.clone())]);
                        resolved
                    }
                });
                let pending: PendingSkin = task
                    .map(|joined| {
                        joined.unwrap_or_else(|error| {
                            LOG.debug(
                                "Device frame resolution task ended early",
                                &[("error", LogValue::error(&error))],
                            );
                            None
                        })
                    })
                    .boxed()
                    .shared();
                state.pending_skins.insert(key, pending.clone());
                pending
            }
        };
        pending.await
    }

    async fn load_skin(key: &AndroidAVDSkinCacheKey, inputs: &ResolverInputs) -> Option<Arc<AndroidResolvedAVDSkin>> {
        if !Self::is_safe_avd_name(&key.avd_name) {
            inputs.log(
                "android_device_frame_unavailable",
                [("avd", key.avd_name.clone()), ("reason", "invalid_avd_name".to_owned())],
            );
            return None;
        }
        match Self::read_skin(key, inputs).await {
            Ok(skin) => Some(Arc::new(skin)),
            Err(failure) => {
                inputs.log(
                    "android_device_frame_unavailable",
                    [("avd", key.avd_name.clone()), ("causeType", failure.cause_type().to_owned())],
                );
                None
            }
        }
    }

    async fn read_skin(
        key: &AndroidAVDSkinCacheKey,
        inputs: &ResolverInputs,
    ) -> Result<AndroidResolvedAVDSkin, FrameFailure> {
        let file_system = inputs.file_system.as_ref();
        let avd_root = Self::avd_folder(&key.avd_name, &inputs.avd_directory, file_system).await;
        let config_data = file_system.read_file(&avd_root.join("config.ini"), MAXIMUM_MANIFEST_BYTES).await?;
        let config = AndroidAVDConfig::parse(&config_data)?;
        let mut candidates = Self::skin_candidates(&config, &avd_root, &inputs.sdk_roots)?;
        if let Some(art_store) = &inputs.art_store
            && let Some(model) = Self::hardware_model(&config)
            && art_store.manifest().skin_files(&model).is_some()
        {
            // No local skin has a layout: the profile's art comes from AOSP, once, then from
            // Trail's data folder. Never awaited here (this may run inside a Session lease and the
            // network may be slow or gone): this answer has no shell, and the art's arrival is
            // pushed (`deviceArt` topic) so the client resolves again.
            if art_store.downloaded_directory(&model).is_none() && !Self::has_layout(&candidates, inputs).await {
                art_store.prefetch(&model);
                inputs.log(
                    "android_device_frame_art_downloading",
                    [("avd", key.avd_name.clone()), ("model", model.clone())],
                );
            }
            candidates.push(art_store.directory(&model));
        }
        let (skin_directory, layout_data, selection) =
            Self::read_skin_layout(config.value("skin.path").unwrap_or(""), &candidates, key, inputs).await?;
        let layout = AndroidAVDSkinLayout::parse(&layout_data)?;
        let plan = layout.plan(&selection)?;

        let background_path = Self::asset_path(&plan.background_image_name, &skin_directory)?;
        let background_data = file_system.read_file(&background_path, device_frame_limits::MAXIMUM_ASSET_BYTES).await?;
        let background_size = AndroidFrameImageMetadata::pixel_size(&background_data)?;
        let mut source = Sha256::new();
        source.update(&config_data);
        source.update(&layout_data);
        source.update(&background_data);
        let background_destination = plan.background_destination(background_size)?;
        let background_content_type = AndroidFrameImageMetadata::content_type(&background_data)?;
        let mut layers = vec![DeviceFrameLayer::new(
            DeviceFrameLayerRole::ShellUnderlay,
            None,
            background_size,
            None,
            background_destination,
            background_content_type,
            background_data,
        )?];

        if let Some(mask_image_name) = &plan.mask_image_name {
            let mask_path = Self::asset_path(mask_image_name, &skin_directory)?;
            let mask_data = file_system.read_file(&mask_path, device_frame_limits::MAXIMUM_ASSET_BYTES).await?;
            let mask_size = AndroidFrameImageMetadata::pixel_size(&mask_data)?;
            let mask_destination = plan.mask_destination(mask_size)?;
            let mask_content_type = AndroidFrameImageMetadata::content_type(&mask_data)?;
            source.update(&mask_data);
            layers.push(DeviceFrameLayer::new(
                DeviceFrameLayerRole::DisplayMask,
                Some(DeviceFrameMaskPolarity::OccludedAlpha),
                mask_size,
                None,
                mask_destination,
                mask_content_type,
                mask_data,
            )?);
        }

        let digest: String = source.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
        Ok(AndroidResolvedAVDSkin {
            frame_size: plan.frame_size,
            display_rect: plan.display_rect,
            corner_radii: plan.corner_radii,
            source_revision: format!("android-avd-skin-{digest}"),
            layers,
        })
    }

    pub(crate) fn is_safe_avd_name(value: &str) -> bool {
        !value.is_empty()
            && !value.contains("..")
            && !value.contains('/')
            && !value.contains('\\')
            && !value.contains('\0')
    }

    /// The skin folders Trail tries for an AVD, in order: the declared `skin.path` where the
    /// Emulator looks for it, then the SDK's skin for the AVD's hardware profile
    /// (`<sdk>/skins/<hw.device.name>`). `avdmanager create avd -d pixel_8` writes no skin lines,
    /// and a declared skin may be gone from this host; the profile's skin is the same art Android
    /// Studio would have declared, so Trail shows the frame without touching `config.ini`. A skin
    /// turned off on purpose (`_no_skin`, `WxH`) has no candidates: Trail leaves it off.
    fn skin_candidates(
        config: &AndroidAVDConfig,
        avd_root: &Path,
        sdk_roots: &[PathBuf],
    ) -> Result<Vec<PathBuf>, AndroidDeviceFrameResolutionError> {
        let declared = config.value("skin.path").map(str::trim).filter(|declared| !declared.is_empty());
        if let Some(declared) = declared
            && AndroidAVDSkinInspector::is_deliberately_frameless(declared)
        {
            return Err(AndroidDeviceFrameResolutionError::MissingSkinPath);
        }
        let mut candidates = Vec::new();
        if let Some(declared) = declared {
            candidates.extend(Self::skin_directory_candidates(declared, avd_root, sdk_roots)?);
        }
        let profile: Vec<PathBuf> = Self::hardware_profile_skin_candidates(config, sdk_roots)
            .into_iter()
            .filter(|candidate| !candidates.contains(candidate))
            .collect();
        candidates.extend(profile);
        if candidates.is_empty() {
            return Err(AndroidDeviceFrameResolutionError::MissingSkinPath);
        }
        Ok(candidates)
    }

    /// Whether any candidate holds a layout the resolver reads (flat or per posture), through the
    /// same file system the frame is read with. Only asked before downloading art.
    async fn has_layout(candidates: &[PathBuf], inputs: &ResolverInputs) -> bool {
        let mut misses: Vec<String> = Vec::new();
        for directory in candidates {
            for path in AndroidDeviceArtManifest::LAYOUT_PATHS {
                let file = directory.join(path);
                match inputs.file_system.read_file(&file, MAXIMUM_MANIFEST_BYTES).await {
                    Ok(_) => return true,
                    Err(error) => misses.push(format!("{}: {error}", file.display())),
                }
            }
        }
        inputs.log("android_device_frame_no_local_skin", [("misses", misses.join("; "))]);
        false
    }

    /// The skin folder of the AVD's hardware profile (`hw.device.name`), or `None` when absent.
    pub(crate) fn hardware_model(config: &AndroidAVDConfig) -> Option<String> {
        config.value("hw.device.name").and_then(Self::skin_folder_name)
    }

    /// Android Studio's skin folder for a hardware profile id: current ids already are the folder
    /// (`pixel_8`); legacy ones carry spaces and capitals (`Nexus 5` → `nexus_5`). `None` when
    /// empty or not a plain folder name.
    pub(crate) fn skin_folder_name(profile: &str) -> Option<String> {
        let folder = trim_horizontal(profile).to_lowercase().replace(' ', "_");
        Self::is_safe_avd_name(&folder).then_some(folder)
    }

    /// `<sdk>/skins/<hw.device.name>` under each SDK root; none when the profile is absent or not
    /// a plain folder name.
    fn hardware_profile_skin_candidates(config: &AndroidAVDConfig, sdk_roots: &[PathBuf]) -> Vec<PathBuf> {
        let Some(model) = Self::hardware_model(config) else { return Vec::new() };
        sdk_roots.iter().map(|root| standardized(&root.join("skins").join(&model))).collect()
    }

    /// Where a `skin.path` may live, in the Emulator's order: an absolute path as is; a relative
    /// one under each SDK root (`<sdk>/<path>`, then `<sdk>/skins/<path>`), then under the AVD.
    pub(crate) fn skin_directory_candidates(
        raw_path: &str,
        avd_root: &Path,
        sdk_roots: &[PathBuf],
    ) -> Result<Vec<PathBuf>, AndroidDeviceFrameResolutionError> {
        let unquoted = raw_path.trim();
        if unquoted.is_empty() {
            return Err(AndroidDeviceFrameResolutionError::MissingSkinPath);
        }
        if Path::new(unquoted).has_root() {
            return Ok(vec![standardized(Path::new(unquoted))]);
        }
        let mut candidates = Vec::new();
        for root in sdk_roots {
            candidates.push(root.join(unquoted));
            candidates.push(root.join("skins").join(unquoted));
        }
        candidates.push(avd_root.join(unquoted));
        Ok(candidates.iter().map(|candidate| standardized(candidate)).collect())
    }

    /// The first candidate that has a `layout`; each miss is logged so a missing frame is
    /// traceable to the paths that were tried.
    ///
    /// A flat skin keeps `layout` at its root and is matched by screen orientation. A foldable
    /// skin has no root `layout`; it ships one folder per posture (`closed/` = cover, `default/` =
    /// inner) and the lit panel picks the folder. A foldable skin with no known posture is
    /// unavailable: the panel is never guessed.
    async fn read_skin_layout(
        raw_path: &str,
        candidates: &[PathBuf],
        key: &AndroidAVDSkinCacheKey,
        inputs: &ResolverInputs,
    ) -> Result<(PathBuf, Vec<u8>, AndroidSkinLayoutSelection), FrameFailure> {
        let mut last_error: Option<FrameFailure> = None;
        for directory in candidates {
            let mut attempts = vec![(directory.clone(), AndroidSkinLayoutSelection::Orientation(key.orientation))];
            if let Some(posture) = key.posture {
                attempts.push((
                    directory.join(skin_directory_name(posture)),
                    AndroidSkinLayoutSelection::SoleDeclaredLayout,
                ));
            }
            for (skin_directory, selection) in attempts {
                let layout_path = skin_directory.join("layout");
                match inputs.file_system.read_file(&layout_path, MAXIMUM_MANIFEST_BYTES).await {
                    Ok(data) => return Ok((skin_directory, data, selection)),
                    Err(error) => {
                        inputs.log(
                            "android_device_frame_skin_candidate_missing",
                            [
                                ("skinPath", raw_path.to_owned()),
                                ("candidate", skin_directory.display().to_string()),
                                ("posture", key.posture.map_or("none", |posture| posture.as_str()).to_owned()),
                                ("error", error.to_string()),
                            ],
                        );
                        last_error = Some(FrameFailure::File(error));
                    }
                }
            }
        }
        Err(last_error.unwrap_or(FrameFailure::Resolution(AndroidDeviceFrameResolutionError::MissingSkinPath)))
    }

    fn asset_path(name: &str, directory: &Path) -> Result<PathBuf, AndroidDeviceFrameResolutionError> {
        if name.is_empty() || name.starts_with('/') || name.contains('\\') {
            return Err(AndroidDeviceFrameResolutionError::UnsafeAssetPath);
        }
        let root = standardized(directory);
        let asset = standardized(&root.join(name));
        if !asset.starts_with(&root) || asset == root {
            return Err(AndroidDeviceFrameResolutionError::UnsafeAssetPath);
        }
        Ok(asset)
    }

    fn default_debug_log(event: &'static str, context: &BTreeMap<&'static str, String>) {
        let fields = context.iter().map(|(key, value)| format!("{key}={value}")).collect::<Vec<_>>().join(" ");
        LOG.debug(event, &[("fields", LogValue::private(fields))]);
    }
}

#[async_trait]
impl AndroidDeviceFrameResolving for AndroidAVDDeviceFrameResolver {
    async fn resolve_device_frame(
        &self,
        avd_name: &str,
        screen_geometry: &ScreenGeometry,
    ) -> Option<PlatformDeviceFrame> {
        if !matches!(screen_geometry.orientation, ScreenOrientation::Portrait | ScreenOrientation::Landscape) {
            self.inputs.log(
                "android_device_frame_geometry_unavailable",
                [("avd", avd_name.to_owned()), ("reason", "unknown_screen_orientation".to_owned())],
            );
            return None;
        }
        let skin = self.skin(avd_name, screen_geometry.orientation, screen_geometry.posture()).await?;
        match skin.make_frame(*screen_geometry) {
            Ok(frame) => Some(frame),
            Err(error) => {
                self.inputs.log(
                    "android_device_frame_geometry_unavailable",
                    [("avd", avd_name.to_owned()), ("causeType", FrameFailure::Trail(error).cause_type().to_owned())],
                );
                None
            }
        }
    }

    async fn natural_screen_geometry(&self, avd_name: &str) -> Option<ScreenGeometry> {
        if !Self::is_safe_avd_name(avd_name) {
            return None;
        }
        let file_system = self.inputs.file_system.as_ref();
        let config_path = Self::avd_folder(avd_name, &self.inputs.avd_directory, file_system).await.join("config.ini");
        let geometry = match file_system.read_file(&config_path, MAXIMUM_MANIFEST_BYTES).await {
            Ok(data) => AndroidAVDConfig::parse(&data)
                .map_err(FrameFailure::from)
                .and_then(|config| Self::natural_geometry(&config).map_err(FrameFailure::from)),
            Err(error) => Err(FrameFailure::from(error)),
        };
        match geometry {
            Ok(Some(geometry)) => Some(geometry),
            Ok(None) => {
                self.inputs.log(
                    "android_device_frame_geometry_unavailable",
                    [("avd", avd_name.to_owned()), ("reason", "missing_lcd".to_owned())],
                );
                None
            }
            Err(failure) => {
                self.inputs.log(
                    "android_device_frame_geometry_unavailable",
                    [("avd", avd_name.to_owned()), ("causeType", failure.cause_type().to_owned())],
                );
                None
            }
        }
    }

    async fn invalidate_device_frame(&self, avd_name: &str) {
        let mut state = locked(&self.state);
        state.cached_skins.retain(|key, _| key.avd_name != avd_name);
        // A resolution already running read the files before the change: it must neither be
        // joined by a new request nor cache its result.
        state.pending_skins.retain(|key, _| key.avd_name != avd_name);
        *state.invalidations.entry(avd_name.to_owned()).or_insert(0) += 1;
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct AndroidAVDSkinCacheKey {
    avd_name: String,
    orientation: ScreenOrientation,
    posture: Option<DevicePosture>,
}

/// The folder of the official Android Studio foldable skin that holds this posture's art.
fn skin_directory_name(posture: DevicePosture) -> &'static str {
    match posture {
        DevicePosture::Folded => "closed",
        DevicePosture::Unfolded => "default",
    }
}

struct AndroidResolvedAVDSkin {
    frame_size: ScreenPixelSize,
    display_rect: ScreenRect,
    corner_radii: DeviceFrameCornerRadii,
    source_revision: String,
    layers: Vec<DeviceFrameLayer>,
}

impl AndroidResolvedAVDSkin {
    fn make_frame(&self, screen_geometry: ScreenGeometry) -> Result<PlatformDeviceFrame, TrailError> {
        PlatformDeviceFrame::new(PlatformDeviceFrameFields {
            screen_geometry,
            frame_size: self.frame_size,
            display_rect: self.display_rect,
            corner_radii: self.corner_radii,
            source_revision: self.source_revision.clone(),
            layers: self.layers.clone(),
            buttons: Vec::new(),
        })
    }
}

/// An AVD ini: `key=value` lines, comments (`#`, `;`) skipped, quotes removed, the last value of a
/// key winning.
#[derive(Debug, Clone, Default)]
pub(crate) struct AndroidAVDConfig {
    values: HashMap<String, String>,
}

impl AndroidAVDConfig {
    pub(crate) fn parse(data: &[u8]) -> Result<Self, AndroidDeviceFrameResolutionError> {
        let text = std::str::from_utf8(data).map_err(|_| AndroidDeviceFrameResolutionError::InvalidConfigEncoding)?;
        let mut values = HashMap::new();
        for raw_line in lines(text) {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
                continue;
            }
            let Some((key, raw_value)) = line.split_once('=') else { continue };
            let key = key.trim();
            if key.is_empty() {
                continue;
            }
            values.insert(key.to_owned(), Self::unquote(raw_value.trim()).to_owned());
        }
        Ok(Self { values })
    }

    pub(crate) fn value(&self, key: &str) -> Option<&str> {
        self.values.get(key).map(String::as_str)
    }

    fn unquote(value: &str) -> &str {
        let mut characters = value.chars();
        match (characters.next(), characters.next_back()) {
            (Some(first), Some(last)) if (first == '"' || first == '\'') && last == first => {
                &value[first.len_utf8()..value.len() - last.len_utf8()]
            }
            _ => value,
        }
    }
}

/// Why an AVD's skin could not be read into a frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum AndroidDeviceFrameResolutionError {
    NotARegularFile,
    FileTooLarge { actual_bytes: usize, maximum_bytes: usize },
    InvalidConfigEncoding,
    InvalidLayoutEncoding,
    MissingSkinPath,
    MissingLayoutVariant(String),
    MissingLayoutPart(String),
    InvalidLayoutValue(String),
    MalformedLayout,
    DisplayOutsideFrame,
    BackgroundOutsideFrame,
    UnsupportedMaskDimensions,
    UnsafeAssetPath,
    RotatedArtworkPart,
    UnsupportedDeviceRotation(i64),
    UnknownScreenOrientation,
    UnsupportedImageFormat,
    MalformedImage,
}

impl std::fmt::Display for AndroidDeviceFrameResolutionError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotARegularFile => formatter.write_str("notARegularFile"),
            Self::FileTooLarge { actual_bytes, maximum_bytes } => {
                write!(formatter, "fileTooLarge(actualBytes: {actual_bytes}, maximumBytes: {maximum_bytes})")
            }
            Self::InvalidConfigEncoding => formatter.write_str("invalidConfigEncoding"),
            Self::InvalidLayoutEncoding => formatter.write_str("invalidLayoutEncoding"),
            Self::MissingSkinPath => formatter.write_str("missingSkinPath"),
            Self::MissingLayoutVariant(name) => write!(formatter, "missingLayoutVariant({name})"),
            Self::MissingLayoutPart(name) => write!(formatter, "missingLayoutPart({name})"),
            Self::InvalidLayoutValue(name) => write!(formatter, "invalidLayoutValue({name})"),
            Self::MalformedLayout => formatter.write_str("malformedLayout"),
            Self::DisplayOutsideFrame => formatter.write_str("displayOutsideFrame"),
            Self::BackgroundOutsideFrame => formatter.write_str("backgroundOutsideFrame"),
            Self::UnsupportedMaskDimensions => formatter.write_str("unsupportedMaskDimensions"),
            Self::UnsafeAssetPath => formatter.write_str("unsafeAssetPath"),
            Self::RotatedArtworkPart => formatter.write_str("rotatedArtworkPart"),
            Self::UnsupportedDeviceRotation(rotation) => write!(formatter, "unsupportedDeviceRotation({rotation})"),
            Self::UnknownScreenOrientation => formatter.write_str("unknownScreenOrientation"),
            Self::UnsupportedImageFormat => formatter.write_str("unsupportedImageFormat"),
            Self::MalformedImage => formatter.write_str("malformedImage"),
        }
    }
}

impl std::error::Error for AndroidDeviceFrameResolutionError {}

/// Any failure on the way to a frame: a file the seam could not read, a skin that does not parse,
/// or a value the frame model refuses.
#[derive(Debug)]
pub(crate) enum FrameFailure {
    Resolution(AndroidDeviceFrameResolutionError),
    Trail(TrailError),
    File(io::Error),
}

impl FrameFailure {
    /// The failure's type, for diagnostics that must not carry its (path-bearing) message.
    pub(crate) fn cause_type(&self) -> &'static str {
        match self {
            Self::Resolution(_) => std::any::type_name::<AndroidDeviceFrameResolutionError>(),
            Self::Trail(_) => std::any::type_name::<TrailError>(),
            Self::File(error) => {
                if error.get_ref().is_some_and(|inner| inner.is::<AndroidDeviceFrameResolutionError>()) {
                    std::any::type_name::<AndroidDeviceFrameResolutionError>()
                } else {
                    std::any::type_name::<io::Error>()
                }
            }
        }
    }
}

impl std::fmt::Display for FrameFailure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Resolution(error) => std::fmt::Display::fmt(error, formatter),
            Self::Trail(error) => std::fmt::Display::fmt(error, formatter),
            Self::File(error) => std::fmt::Display::fmt(error, formatter),
        }
    }
}

impl std::error::Error for FrameFailure {}

impl From<AndroidDeviceFrameResolutionError> for FrameFailure {
    fn from(error: AndroidDeviceFrameResolutionError) -> Self {
        Self::Resolution(error)
    }
}

impl From<TrailError> for FrameFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

impl From<io::Error> for FrameFailure {
    fn from(error: io::Error) -> Self {
        Self::File(error)
    }
}
