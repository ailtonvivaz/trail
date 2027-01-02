//! The Session of exactly one iOS Simulator generation.
//!
//! Every capability is a host path: SimulatorKit stream and screenshot, HID pointer and keyboard,
//! the host accessibility tree for perception and element input, device frame, simctl applications.
//! On a multi-panel device (iPhone Duo) the host is also the lit-panel authority
//! (`IosHostFoldController`): CoreDevice reports which panel is lit and how it is rotated, so
//! geometry, screenshot, input targeting and the stream's panel are read from it.

mod capabilities;
mod display;
mod element_input;
mod input;
mod screen_reader;

use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use futures_util::FutureExt as _;
use futures_util::future::Shared;
use trail_base::{ContinuousRuntimeClock, DeviceId, RuntimeClock as _, TrailError, TrailErrorCode, TrailResult};
use trail_ios_applications::IosSimulatorApplicationProvider;
use trail_ios_core_device::{IosCoreDeviceFoldHardware, IosFoldHardware};
use trail_ios_frame::{IosDeviceFrameResolver, IosDeviceFrameResolving};
use trail_ios_guest::{
    IosSimulatorApplicationContextOptions, IosSimulatorApplicationContextProvider, IosSimulatorVoiceOver,
    recovering_stale_accessibility_root,
};
use trail_ios_input::{
    IosAccessibilityPerceptionMapper, IosAccessibilitySurfaceReading, IosSimulatorGuestNotifier,
    IosSimulatorInputTransport, IosSimulatorInputTransportFactory,
};
use trail_ios_profile::SimulatorFeatureGate;
use trail_ios_stream::{
    IosSimulatorScreenshotCapturing, IosSimulatorScreenshotProvider, IosSimulatorStreamHub, IosSimulatorStreamHubbing,
};
use trail_ios_toolchain::{
    IosSimulatorDiscoveryParser, IosSimulatorGuestServices, IosSimulatorHostScreenGeometry,
    IosSimulatorHostScreenGeometryResolving, IosSimulatorVersion, LOG, SharedCommandExecutor,
};
use trail_logging::LogValue;
use trail_runtime::{
    PerceptionRequest, PlatformPerceptionObservation, PlatformScreenshot, ScreenCoverAge, SessionTeardownReport,
};
use trail_screen_recording::ScreenVideoSoundFiles;

use display::DisplayState;

type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send>>;

/// Opens the CoreDevice readings of this Simulator's displays and hinge.
pub type FoldHardwareOpener = Arc<dyn Fn() -> TrailResult<Arc<dyn IosFoldHardware>> + Send + Sync>;

/// VoiceOver's setting as the guest has it now, asked before a touch.
pub type VoiceOverTouchReading = Arc<dyn Fn() -> BoxFuture<TrailResult<bool>> + Send + Sync>;

/// What a Session is made of. [`IosSimulatorSessionParts::new`] fills the production parts; a test
/// replaces what it fakes.
pub struct IosSimulatorSessionParts {
    pub device_id: DeviceId,
    pub runtime_identifier: String,
    pub response_timeout: Duration,
    /// Releases the adapter's generation reservation once nothing of this Session remains.
    pub release_reservation: Box<dyn FnOnce() -> BoxFuture<()> + Send>,
    /// Reads the accessibility tree for element targeting. `None` only in tests and in a
    /// composition that did not wire one; perception and element input are then unavailable.
    pub accessibility_surface: Option<Arc<dyn IosAccessibilitySurfaceReading>>,
    pub hid: Arc<dyn IosSimulatorInputTransport>,
    pub guest_notifier: IosSimulatorGuestNotifier,
    pub stream_hub: Arc<dyn IosSimulatorStreamHubbing>,
    pub host_screen_geometry: Arc<dyn IosSimulatorHostScreenGeometryResolving>,
    pub application_context_provider: Arc<IosSimulatorApplicationContextProvider>,
    pub application_provider: Arc<IosSimulatorApplicationProvider>,
    pub device_frame_resolver: Arc<dyn IosDeviceFrameResolving>,
    pub screenshot_provider: Arc<dyn IosSimulatorScreenshotCapturing>,
    pub fold_hardware: FoldHardwareOpener,
    pub guest_services: IosSimulatorGuestServices,
    /// The Session's VoiceOver; `None` in a composition that wired none.
    pub voice_over: Option<Arc<IosSimulatorVoiceOver>>,
    /// Replaces the VoiceOver helper's own reading.
    pub read_voice_over_for_touch: Option<VoiceOverTouchReading>,
}

impl IosSimulatorSessionParts {
    /// Inside a Tokio runtime, which the stream hub keeps.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        device_id: DeviceId,
        runtime_identifier: &str,
        session_generation: u64,
        response_timeout_nanoseconds: u64,
        xcrun_path: &str,
        command_executor: SharedCommandExecutor,
        feature_gate: Option<Arc<SimulatorFeatureGate>>,
        sound: Option<Arc<dyn ScreenVideoSoundFiles>>,
    ) -> Self {
        let udid = device_id.native_identifier().to_owned();
        Self {
            runtime_identifier: runtime_identifier.to_owned(),
            response_timeout: Duration::from_nanos(response_timeout_nanoseconds),
            release_reservation: Box::new(|| Box::pin(async {})),
            accessibility_surface: None,
            hid: IosSimulatorInputTransportFactory::make(&udid),
            guest_notifier: IosSimulatorGuestNotifier::new(&udid, None),
            stream_hub: Arc::new(IosSimulatorStreamHub::new(&udid, tokio::runtime::Handle::current(), sound)),
            host_screen_geometry: Arc::new(IosSimulatorHostScreenGeometry::new(&udid)),
            application_context_provider: Arc::new(IosSimulatorApplicationContextProvider::new(
                &udid,
                IosSimulatorApplicationContextOptions {
                    xcrun_path: xcrun_path.to_owned(),
                    command_executor: command_executor.clone(),
                    generation: session_generation,
                    ..IosSimulatorApplicationContextOptions::default()
                },
            )),
            application_provider: Arc::new(IosSimulatorApplicationProvider::new(
                device_id.clone(),
                xcrun_path,
                command_executor.clone(),
                feature_gate,
            )),
            device_frame_resolver: Arc::new(IosDeviceFrameResolver::for_simulator(&udid, xcrun_path, command_executor)),
            screenshot_provider: Arc::new(IosSimulatorScreenshotProvider::new(&udid)),
            fold_hardware: Arc::new(move || {
                Ok(Arc::new(IosCoreDeviceFoldHardware::live(&udid)?) as Arc<dyn IosFoldHardware>)
            }),
            guest_services: IosSimulatorGuestServices::default(),
            voice_over: None,
            read_voice_over_for_touch: None,
            device_id,
        }
    }
}

pub struct IosSimulatorSessionConnection {
    this: Weak<Self>,
    device_id: DeviceId,
    response_timeout: Duration,
    accessibility_surface: Option<Arc<dyn IosAccessibilitySurfaceReading>>,
    hid: Arc<dyn IosSimulatorInputTransport>,
    guest_notifier: IosSimulatorGuestNotifier,
    stream_hub: Arc<dyn IosSimulatorStreamHubbing>,
    host_screen_geometry: Arc<dyn IosSimulatorHostScreenGeometryResolving>,
    application_context_provider: Arc<IosSimulatorApplicationContextProvider>,
    application_provider: Arc<IosSimulatorApplicationProvider>,
    device_frame_resolver: Arc<dyn IosDeviceFrameResolving>,
    screenshot_provider: Arc<dyn IosSimulatorScreenshotCapturing>,
    fold_hardware: FoldHardwareOpener,
    guest_services: IosSimulatorGuestServices,
    voice_over: Option<Arc<IosSimulatorVoiceOver>>,
    supports_voice_over_touch: bool,
    read_voice_over_for_touch: Option<VoiceOverTouchReading>,
    /// VoiceOver was already on when this Session opened its HID connection: VoiceOver drops
    /// touches from a connection that came before it, so the first touch turns it off and on again.
    voice_over_predates_touch: AtomicBool,
    display: Mutex<DisplayState>,
    cover_age: Mutex<ScreenCoverAge>,
    teardown: Mutex<Teardown>,
}

enum Teardown {
    Open(Option<Box<dyn FnOnce() -> BoxFuture<()> + Send>>),
    Closing(Shared<BoxFuture<SessionTeardownReport>>),
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // What these guard is replaced whole, never left half written.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A monotonic reading in nanoseconds.
fn now() -> u64 {
    ContinuousRuntimeClock.now()
}

impl IosSimulatorSessionConnection {
    pub(crate) const MINIMUM_VOICE_OVER_TOUCH_MAJOR_VERSION: i64 = 27;

    pub fn new(parts: IosSimulatorSessionParts) -> Arc<Self> {
        let version = IosSimulatorDiscoveryParser::version_text(&parts.runtime_identifier);
        let version = version.as_deref().and_then(IosSimulatorVersion::parse);
        Arc::new_cyclic(|this| Self {
            this: this.clone(),
            supports_voice_over_touch: version
                .is_some_and(|version| version.major >= Self::MINIMUM_VOICE_OVER_TOUCH_MAJOR_VERSION),
            device_id: parts.device_id,
            response_timeout: parts.response_timeout,
            accessibility_surface: parts.accessibility_surface,
            hid: parts.hid,
            guest_notifier: parts.guest_notifier,
            stream_hub: parts.stream_hub,
            host_screen_geometry: parts.host_screen_geometry,
            application_context_provider: parts.application_context_provider,
            application_provider: parts.application_provider,
            device_frame_resolver: parts.device_frame_resolver,
            screenshot_provider: parts.screenshot_provider,
            fold_hardware: parts.fold_hardware,
            guest_services: parts.guest_services,
            voice_over: parts.voice_over,
            read_voice_over_for_touch: parts.read_voice_over_for_touch,
            voice_over_predates_touch: AtomicBool::new(false),
            display: Mutex::default(),
            cover_age: Mutex::default(),
            teardown: Mutex::new(Teardown::Open(Some(parts.release_reservation))),
        })
    }

    fn udid(&self) -> &str {
        self.device_id.native_identifier()
    }

    fn require_available(&self) -> TrailResult<()> {
        match &*locked(&self.teardown) {
            Teardown::Open(_) => Ok(()),
            Teardown::Closing(_) => {
                Err(TrailError::new(TrailErrorCode::RunnerUnavailable, "The iOS Simulator Session is shutting down."))
            }
        }
    }

    /// Functional round-trip of this platform's substrate. Perception and element input read the
    /// host accessibility tree, so the substrate is the host: CoreSimulator still reports the
    /// device booted with its geometry.
    async fn ping_host(&self) -> TrailResult<()> {
        self.require_available()?;
        let resolved = self.host_screen_geometry.resolve().await?;
        self.require_available()?;
        locked(&self.display).host_geometry_seed = Some(resolved);
        Ok(())
    }

    async fn prepare_interactive_input(&self) -> TrailResult<()> {
        self.require_available()?;
        self.hid.prepare(self.is_multi_panel().await?).await
    }

    /// Prepares the host substrate before the generation is published: HID services, the
    /// presented-screenshot source and the host geometry seed. Only the geometry is required; a
    /// multi-panel device also resolves its lit panel, so geometry, stream and input never guess.
    pub(crate) async fn prepare_host_substrate(&self) -> TrailResult<()> {
        self.require_available()?;
        self.host_geometry().await?;
        let multi_panel = self.is_multi_panel().await?;
        if multi_panel {
            self.attach_lit_panel_observer().await?;
            self.current_screen_geometry().await?;
        }
        if self.supports_voice_over_touch && self.voice_over_is_on() {
            self.voice_over_predates_touch.store(true, Ordering::Release);
        }
        // A transport pays a one-time cost before its first event: `dtuhidd` launches on demand and
        // creates its HID services per peer; Indigo loads SimulatorKit and builds its client. Move
        // that into Session readiness so the user's first pointer phase is not delayed.
        if let Err(error) = self.hid.prepare(multi_panel).await {
            LOG.debug(
                "Interactive input prewarm was unavailable; the first input will retry",
                &[("cause", LogValue::error(&error))],
            );
        }
        match self.screenshot_provider.prepare().await {
            Ok(()) => Ok(()),
            Err(error) if error.code == TrailErrorCode::Cancelled => Err(error),
            Err(error) => {
                LOG.debug(
                    "SimulatorKit screenshot prewarm failed; the first capture will retry",
                    &[("cause", LogValue::error(&error))],
                );
                Ok(())
            }
        }
    }

    async fn take_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        self.require_available()?;
        // On a multi-panel device: the presented surface of the lit panel, upright.
        let multi_panel = self.is_multi_panel().await?;
        let kept = locked(&self.display).screenshot_geometry_seed.filter(|_| !multi_panel);
        let seed = match kept {
            Some(seed) => seed,
            None => self.current_screen_geometry().await?,
        };
        let screenshot = self.screenshot_provider.capture(seed).await?;
        self.require_available()?;
        if !multi_panel {
            locked(&self.display).screenshot_geometry_seed = Some(screenshot.geometry);
        }
        Ok(screenshot)
    }

    /// Perception is the host accessibility tree of the frontmost application: the tree the tap
    /// acts on. The Runtime checks it against the application context.
    async fn read_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.require_available()?;
        let reader = self.perception_reader()?;
        let started = now();
        let geometry = self.current_screen_geometry().await?;
        let geometry_done = now();
        let read = || async {
            self.require_available()?;
            Ok(reader.perception_tree(self.udid(), geometry).await?.attributed())
        };
        let restore = || async {
            match &self.voice_over {
                Some(voice_over) => voice_over.restore_app_access().await,
                None => Ok(false),
            }
        };
        let tree = recovering_stale_accessibility_root(read, restore).await?;
        let read_done = now();
        self.require_available()?;
        let observation = IosAccessibilityPerceptionMapper::observation(&tree, &request.application_id)?;
        // Where a Perception read spends its time, beside the bridge's own line (mapping takes
        // ~0.1 ms).
        LOG.debug(
            "perception capture",
            &[
                ("nodes", LogValue::public(tree.nodes.len())),
                ("geometryUs", LogValue::public((geometry_done - started) / 1_000)),
                ("readUs", LogValue::public((read_done - geometry_done) / 1_000)),
            ],
        );
        Ok(observation)
    }

    fn perception_reader(&self) -> TrailResult<Arc<dyn IosAccessibilitySurfaceReading>> {
        self.accessibility_surface.clone().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Trail has no accessibility reader wired, so iOS Perception is unavailable.",
            )
            .detail("capability", "perception")
        })
    }

    /// Ends the Session once; every caller gets the same report. The teardown runs in a task of its
    /// own, so a caller that gives up does not leave it halfway.
    async fn shut_down(&self) -> SessionTeardownReport {
        let report = {
            let mut teardown = locked(&self.teardown);
            match &mut *teardown {
                Teardown::Closing(report) => report.clone(),
                Teardown::Open(release) => {
                    let report = self.begin_teardown(release.take()).shared();
                    *teardown = Teardown::Closing(report.clone());
                    report
                }
            }
        };
        report.await
    }

    fn begin_teardown(
        &self,
        release: Option<Box<dyn FnOnce() -> BoxFuture<()> + Send>>,
    ) -> BoxFuture<SessionTeardownReport> {
        self.stream_hub.shutdown();
        let display = locked(&self.display).close();
        let (hid, screenshots, voice_over) =
            (self.hid.clone(), self.screenshot_provider.clone(), self.voice_over.clone());
        let task = tokio::spawn(async move {
            // VoiceOver stays as it is (only the daemon stopping puts it back); its helper ends.
            if let Some(voice_over) = voice_over {
                voice_over.close().await;
            }
            screenshots.shutdown().await;
            if let Some(fold) = display.host_fold {
                fold.close();
            }
            if let Some(hardware) = display.single_display_hardware {
                hardware.close();
            }
            hid.close().await;
            if let Some(release) = release {
                release().await;
            }
        });
        Box::pin(async move {
            if let Err(error) = task.await {
                LOG.notice("The iOS Simulator Session teardown did not finish", &[("cause", LogValue::error(&error))]);
                return SessionTeardownReport::new(false, Vec::new());
            }
            SessionTeardownReport::clean()
        })
    }
}
