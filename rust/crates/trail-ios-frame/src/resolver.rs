//! The resolver of one device and what it keeps: each lookup and each frame runs once, however
//! many callers ask at the same time.

use std::collections::HashMap;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use trail_base::TrailResult;
use trail_ios_toolchain::SharedCommandExecutor;
use trail_ios_toolchain::native::pooled;
use trail_logging::LogValue;
use trail_runtime::{HardwareButton, PlatformDeviceFrame, ScreenGeometry};

use crate::LOG;
use crate::button_placement::IosHardwareButtonUsage;
use crate::chrome_source::{
    DEVICE_KIT_CHROME_ROOT, DeviceDisplayProfile, DeviceKitFrameSource, chrome_identifier, display_profiles,
    log_unavailable, resolve_source, standardized,
};
use crate::core_graphics_renderer::CoreGraphicsIosDeviceFrameRenderer;
use crate::device_type::{FoundationIosDeviceKitPlistReader, IosDeviceKitPlistReading, IosDeviceTypeSource};
use crate::frame_builder::{FrameRequest, build_frame};
use crate::geometry::{chrome_volume_jobs_swapped, interface_rotation};
use crate::rendering::IosDeviceFrameRendering;
use crate::simulator_device_type_source::{IosSimulatorDeviceTypeSource, IosSimulatorPlistReader};

/// Rasterization of every resolver takes turns, apart from the media work of the process.
static RENDER_QUEUE: LazyLock<Arc<tokio::sync::Mutex<()>>> = LazyLock::new(Arc::default);

/// Runs blocking work on the render queue; `None` (logged) when its thread ended early. The turn
/// is held until the work ends, also when the caller is gone.
pub(crate) async fn on_render_queue<T: Send + 'static>(body: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    let turn = RENDER_QUEUE.clone().lock_owned().await;
    let work = tokio::task::spawn_blocking(move || {
        let _turn = turn;
        pooled(body)
    });
    match work.await {
        Ok(value) => Some(value),
        Err(error) => {
            LOG.debug("iOS DeviceKit render work ended early", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

#[async_trait]
pub trait IosDeviceFrameResolving: Send + Sync {
    async fn resolve(&self, screen_geometry: &ScreenGeometry) -> TrailResult<Option<PlatformDeviceFrame>>;

    /// The device's pressable hardware buttons and their HID usages, from its DeviceKit chrome, by
    /// the job each does held as `screen_geometry` says (`None`: upright). Empty when the device
    /// type has no DeviceKit chrome.
    async fn hardware_buttons(
        &self,
        screen_geometry: Option<&ScreenGeometry>,
    ) -> TrailResult<HashMap<HardwareButton, IosHardwareButtonUsage>>;
}

#[derive(Debug, Clone)]
struct DeviceTypeResolution {
    bundle_path: PathBuf,
    profile_chrome_identifier: String,
    /// iPadOS gives the volume buttons their job by where they sit: the one to the right or on top
    /// raises the volume, whichever way the iPad is held. An iPhone's keep theirs. A real iPad can
    /// pin them (Settings › Sounds › Fixed Position Volume Controls); the Simulator has no Sounds
    /// settings, so its iPads always follow the orientation (checked on iOS 27.2).
    volume_follows_orientation: bool,
}

/// A lookup under way or done, shared by everyone who asks.
struct Pending<T: Clone> {
    id: u64,
    future: Shared<BoxFuture<'static, T>>,
}

impl<T: Clone> Clone for Pending<T> {
    fn clone(&self) -> Self {
        Self { id: self.id, future: self.future.clone() }
    }
}

#[derive(Default)]
struct Cache {
    next_id: u64,
    /// Static for the life of a live Simulator session.
    device_type: Option<Pending<Option<DeviceTypeResolution>>>,
    /// `capabilities.plist`: for a multi-panel device the lit panel, not the profile, decides the
    /// chrome and the screen corner radii.
    displays: Option<Pending<Arc<Vec<DeviceDisplayProfile>>>>,
    /// One manifest lookup per chrome identifier: a foldable resolves a different chrome for each
    /// lit panel.
    sources: HashMap<String, Pending<Option<Arc<DeviceKitFrameSource>>>>,
    /// Frames by the screen geometry: a turn, a resized display and a posture change make a new
    /// one, while repeated reads never run simctl or rasterize again.
    frames: Vec<(ScreenGeometry, Pending<Option<PlatformDeviceFrame>>)>,
}

impl Cache {
    /// Starts `lookup` in a task of its own, which ends also when every caller is gone.
    fn start<T: Clone + Send + Sync + 'static>(
        &mut self,
        lookup: impl Future<Output = T> + Send + 'static,
        ended_early: impl FnOnce() -> T + Send + 'static,
    ) -> Pending<T> {
        self.next_id += 1;
        let task = tokio::spawn(lookup);
        let future = task
            .map(|joined| {
                joined.unwrap_or_else(|error| {
                    LOG.debug("iOS DeviceKit lookup ended early", &[("error", LogValue::error(&error))]);
                    ended_early()
                })
            })
            .boxed()
            .shared();
        Pending { id: self.next_id, future }
    }
}

fn locked(cache: &Mutex<Cache>) -> MutexGuard<'_, Cache> {
    // Every critical section leaves the cache whole.
    cache.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What a frame lookup that found nothing drops, so the next request looks again. "No frame" is
/// not a fact about the device type: a Simulator still being created has none in `simctl` yet.
#[derive(Clone, Copy)]
struct Attempt {
    frame: u64,
    device_type: u64,
    displays: u64,
}

fn forget(cache: &Mutex<Cache>, attempt: Attempt) {
    let mut cache = locked(cache);
    let before = cache.frames.len();
    cache.frames.retain(|(_, pending)| pending.id != attempt.frame);
    if cache.frames.len() == before {
        return;
    }
    if cache.device_type.as_ref().is_some_and(|pending| pending.id == attempt.device_type) {
        cache.device_type = None;
    }
    if cache.displays.as_ref().is_some_and(|pending| pending.id == attempt.displays) {
        cache.displays = None;
    }
}

/// Resolves the shell of one device. Its methods must run inside a Tokio runtime.
pub struct IosDeviceFrameResolver {
    /// Names the device in debug logs.
    device_udid: String,
    device_type_source: Arc<dyn IosDeviceTypeSource>,
    plist_reader: Arc<dyn IosDeviceKitPlistReading>,
    /// Whether the chrome's buttons stay pressable artwork. Without it a composite's buttons are
    /// drawn into the shell like Home and the ringer, and no usage is listed.
    pressable_buttons: bool,
    chrome_root: PathBuf,
    renderer: Arc<dyn IosDeviceFrameRendering>,
    cache: Arc<Mutex<Cache>>,
}

impl IosDeviceFrameResolver {
    /// Reads Apple's DeviceKit installation, with pressable buttons.
    pub fn new(device_udid: impl Into<String>, device_type_source: Arc<dyn IosDeviceTypeSource>) -> Self {
        Self {
            device_udid: device_udid.into(),
            device_type_source,
            plist_reader: Arc::new(FoundationIosDeviceKitPlistReader),
            pressable_buttons: true,
            chrome_root: PathBuf::from(DEVICE_KIT_CHROME_ROOT),
            renderer: Arc::new(CoreGraphicsIosDeviceFrameRenderer),
            cache: Arc::default(),
        }
    }

    /// The Simulator's resolver: `simctl` names the device type and `plutil` reads its plists.
    pub fn for_simulator(
        device_udid: impl Into<String>,
        xcrun_path: impl Into<String>,
        executor: SharedCommandExecutor,
    ) -> Self {
        let device_udid = device_udid.into();
        let source = IosSimulatorDeviceTypeSource::new(device_udid.clone(), xcrun_path, executor.clone());
        Self::new(device_udid, Arc::new(source)).plist_reader(Arc::new(IosSimulatorPlistReader::new(executor)))
    }

    #[must_use]
    pub fn plist_reader(mut self, reader: Arc<dyn IosDeviceKitPlistReading>) -> Self {
        self.plist_reader = reader;
        self
    }

    #[must_use]
    pub fn pressable_buttons(mut self, pressable: bool) -> Self {
        self.pressable_buttons = pressable;
        self
    }

    #[must_use]
    pub fn chrome_root(mut self, root: &Path) -> Self {
        self.chrome_root = standardized(root);
        self
    }

    #[must_use]
    pub fn renderer(mut self, renderer: Arc<dyn IosDeviceFrameRendering>) -> Self {
        self.renderer = renderer;
        self
    }

    fn device_type_lookup(&self, cache: &mut Cache) -> Pending<Option<DeviceTypeResolution>> {
        if let Some(pending) = &cache.device_type {
            return pending.clone();
        }
        let (udid, source, plists) =
            (self.device_udid.clone(), self.device_type_source.clone(), self.plist_reader.clone());
        let pending = cache.start(
            async move {
                let resolution = async {
                    let Some(device_type) = source.device_type().await? else { return Ok(None) };
                    let identifier = chrome_identifier(&device_type.bundle_path, &*plists).await?;
                    TrailResult::Ok(identifier.map(|identifier| DeviceTypeResolution {
                        volume_follows_orientation: device_type.product_family.as_deref() == Some("iPad"),
                        bundle_path: device_type.bundle_path,
                        profile_chrome_identifier: identifier,
                    }))
                };
                resolution.await.unwrap_or_else(|error| {
                    LOG.debug(
                        "iOS DeviceKit device type resolution failed",
                        &[("udid", LogValue::id(&udid)), ("error", LogValue::error(&error))],
                    );
                    None
                })
            },
            || None,
        );
        cache.device_type = Some(pending.clone());
        pending
    }

    fn displays_lookup(
        &self,
        cache: &mut Cache,
        device_type: Pending<Option<DeviceTypeResolution>>,
    ) -> Pending<Arc<Vec<DeviceDisplayProfile>>> {
        if let Some(pending) = &cache.displays {
            return pending.clone();
        }
        let (udid, plists) = (self.device_udid.clone(), self.plist_reader.clone());
        let pending = cache.start(
            async move {
                let Some(device_type) = device_type.future.await else { return Arc::default() };
                Arc::new(display_profiles(&device_type.bundle_path, &*plists).await.unwrap_or_else(|error| {
                    LOG.debug(
                        "iOS DeviceKit display profiles failed",
                        &[("udid", LogValue::id(&udid)), ("error", LogValue::error(&error))],
                    );
                    Vec::new()
                }))
            },
            Arc::default,
        );
        cache.displays = Some(pending.clone());
        pending
    }

    fn source_lookup(&self) -> impl FnOnce(&Mutex<Cache>, &str) -> Pending<Option<Arc<DeviceKitFrameSource>>> + use<> {
        let (udid, root, pressable) = (self.device_udid.clone(), self.chrome_root.clone(), self.pressable_buttons);
        move |cache, identifier| {
            let mut cache = locked(cache);
            if let Some(pending) = cache.sources.get(identifier) {
                return pending.clone();
            }
            let pending = cache.start(
                {
                    let identifier = identifier.to_owned();
                    async move { resolve_source(&udid, &identifier, &root, pressable).await.map(Arc::new) }
                },
                || None,
            );
            cache.sources.insert(identifier.to_owned(), pending.clone());
            pending
        }
    }

    fn frame_lookup(&self, geometry: &ScreenGeometry) -> Pending<Option<PlatformDeviceFrame>> {
        let source_lookup = self.source_lookup();
        // The whole chain is registered under one lock: two callers never both find nothing and
        // rasterize the same artwork twice.
        let mut cache = locked(&self.cache);
        if let Some((_, pending)) = cache.frames.iter().find(|(key, _)| key == geometry) {
            return pending.clone();
        }
        let device_type = self.device_type_lookup(&mut cache);
        // Also without a lit panel (a cached shell while the device boots or the mirror
        // connects): the default chrome's panel still has its own corner radii.
        let displays = self.displays_lookup(&mut cache, device_type.clone());
        // `start` gives the next id to the frame.
        let attempt = Attempt { frame: cache.next_id + 1, device_type: device_type.id, displays: displays.id };
        let lit_panel = geometry.display.filter(|display| display.panel_count > 1);
        let (udid, renderer, shared, geometry_of_frame) =
            (self.device_udid.clone(), self.renderer.clone(), self.cache.clone(), *geometry);
        let lookup = async move {
            let device_type = device_type.future.await?;
            let mut identifier = device_type.profile_chrome_identifier.clone();
            let displays = displays.future.await;
            let panel_radii = match lit_panel {
                Some(panel) => {
                    let profile = displays.iter().find(|profile| profile.screen_id == Some(panel.identifier));
                    if let Some(chrome) = profile.and_then(DeviceDisplayProfile::trimmed_chrome_identifier) {
                        identifier = chrome;
                    }
                    let radii = profile.and_then(DeviceDisplayProfile::native_radii);
                    if radii.is_none() {
                        log_unavailable(
                            &udid,
                            &format!("no per-corner radii for display {}; deriving from chrome", panel.identifier),
                        );
                    }
                    radii
                }
                // The panel the default chrome draws (the iPhone Duo's cover: square on the hinge
                // side), never radii averaged from the artwork.
                None => displays
                    .iter()
                    .filter(|profile| profile.trimmed_chrome_identifier().as_deref() == Some(identifier.as_str()))
                    .find_map(DeviceDisplayProfile::native_radii),
            };
            let source = source_lookup(&shared, &identifier).future.await?;
            let request = FrameRequest {
                source,
                geometry: geometry_of_frame,
                panel_radii,
                volume_follows_orientation: device_type.volume_follows_orientation,
                renderer,
                device_udid: udid.clone(),
            };
            match build_frame(request).await {
                Ok(frame) => Some(frame),
                Err(error) => {
                    LOG.debug(
                        "iOS DeviceKit frame rendering failed",
                        &[("udid", LogValue::id(&udid)), ("error", LogValue::error(&error))],
                    );
                    None
                }
            }
        };
        let owner = self.cache.clone();
        let ended_owner = self.cache.clone();
        let pending = cache.start(
            async move {
                let frame = lookup.await;
                if frame.is_none() {
                    forget(&owner, attempt);
                }
                frame
            },
            move || {
                forget(&ended_owner, attempt);
                None
            },
        );
        cache.frames.push((*geometry, pending.clone()));
        pending
    }

    async fn chrome(&self) -> Option<(DeviceTypeResolution, Arc<DeviceKitFrameSource>)> {
        // The guard is gone before the first await.
        let device_type = self.device_type_lookup(&mut locked(&self.cache));
        let device_type = device_type.future.await?;
        let source = self.source_lookup()(&self.cache, &device_type.profile_chrome_identifier).future.await?;
        Some((device_type, source))
    }
}

#[async_trait]
impl IosDeviceFrameResolving for IosDeviceFrameResolver {
    async fn resolve(&self, screen_geometry: &ScreenGeometry) -> TrailResult<Option<PlatformDeviceFrame>> {
        Ok(self.frame_lookup(screen_geometry).future.await)
    }

    /// Where iPadOS swapped the volume buttons' jobs for the way the iPad is held, raising the
    /// volume presses the physical button that raises it now. The frame's labels follow the same
    /// rule, so the pointer, the toolbar, the CLI and MCP all mean the same button. Decided from
    /// the chrome's button offsets and the geometry's turn alone: a press never waits for (or
    /// fails with) a frame render.
    async fn hardware_buttons(
        &self,
        screen_geometry: Option<&ScreenGeometry>,
    ) -> TrailResult<HashMap<HardwareButton, IosHardwareButtonUsage>> {
        let Some((device_type, source)) = self.chrome().await else { return Ok(HashMap::new()) };
        let mut usages = source.hardware_buttons.clone();
        if device_type.volume_follows_orientation
            && let Some(geometry) = screen_geometry
            && chrome_volume_jobs_swapped(&source.buttons, interface_rotation(geometry))
            && let Some(up) = usages.get(&HardwareButton::VolumeUp).copied()
            && let Some(down) = usages.get(&HardwareButton::VolumeDown).copied()
        {
            usages.insert(HardwareButton::VolumeUp, down);
            usages.insert(HardwareButton::VolumeDown, up);
        }
        Ok(usages)
    }
}
