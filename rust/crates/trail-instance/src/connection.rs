use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, Ordering},
};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_application::{
    ApplicationConnection, ApplicationContextConnection, ApplicationContextObservationStream, ApplicationDetails,
    ApplicationIcon, ApplicationLaunchOptions, InstalledApplication,
};
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, ChangeSignal, EventStream, SharedClock, TrailError, TrailErrorCode,
    TrailResult, event_stream,
};
use trail_device::{ScreenContentChangeObserving, ScreenGeometryChangeObserving};
use trail_runtime::{
    ApplicationContextFields, ApplicationContextObservation, ApplicationSurface, DeviceSessionConnection,
    InputConnection, PerceptionOutputConnection, PerceptionRequest, PlatformPerceptionObservation, PlatformScreenshot,
    ScreenGeometry, ScreenOutputConnection, SessionTeardownReport,
};

use super::{
    InstanceControl, disconnected,
    hub::{Consumer, Hub},
    unavailable,
};
use image::GenericImageView;
use trail_runtime::{PlatformScreenVideoRecording, ScreenVideoConnection, ScreenVideoRequest};
use trail_runtime::{
    PlatformVisualObservationSubscription, PlatformVisualSample, ScreenStreamEpoch, VisualOutputConnection,
    visual_observation_limits,
};
use trail_screen_recording::{EncodedScreenVideoRecorder, EncodedScreenVideoStart};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamOutputConnection};

/// A Session can see a new viewport in a frame, a screenshot or an inspection before
/// the next geometry read. Wake subscribers once, without starting another engine feed.
#[derive(Default)]
pub(super) struct GeometryFeed {
    last: Mutex<Option<GeometryReading>>,
    changes: ChangeSignal<()>,
}

struct GeometryReading {
    geometry: ScreenGeometry,
    native: bool,
}

impl GeometryFeed {
    pub(super) fn record(&self, geometry: ScreenGeometry) {
        self.observe(GeometryReading { geometry, native: true });
    }

    /// A capture can be 2x on a 3x display. Only its logical viewport and orientation
    /// describe the screen. Its encoded dimensions must never replace the native scale.
    pub(super) fn record_frame(&self, geometry: ScreenGeometry) {
        self.observe(GeometryReading { geometry, native: false });
    }

    fn observe(&self, next: GeometryReading) {
        let mut last = self.last.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let changed = last.as_ref().is_some_and(|before| {
            let (a, b) = (before.geometry, next.geometry);
            if before.native && next.native {
                a != b
            } else {
                a.viewport_in_screen_points != b.viewport_in_screen_points
                    || a.device_physical_orientation != b.device_physical_orientation
                    || a.display != b.display
            }
        });
        if changed || next.native || last.is_none() {
            *last = Some(next);
        }
        drop(last);
        if changed {
            self.changes.notify_all();
        }
    }

    pub(super) fn subscribe(&self) -> EventStream<()> {
        self.changes.changes(None)
    }
}

/// Who owns the engine's home screen: no app does, and reading or touching it names this instead.
pub(crate) const HOME: &str = "app-instance.home";

pub(crate) struct Connection {
    video: Hub,
    sounds: Arc<dyn trail_screen_recording::ScreenVideoSoundFiles>,
    geometry: Arc<GeometryFeed>,
    held_buttons: Mutex<HashMap<trail_runtime::HardwareButton, u64>>,
    pub(super) app: String,
    pub(super) control: Arc<dyn InstanceControl>,
    pub(super) events: Arc<super::SimulationEvents>,
    generation: u64,
    sequence: Arc<AtomicU64>,
    closed: CancellationToken,
    pub(super) clock: SharedClock,
}

impl Connection {
    pub(crate) fn new(
        app: String,
        control: Arc<dyn InstanceControl>,
        events: Arc<super::SimulationEvents>,
        generation: u64,
        clock: SharedClock,
        sounds: Arc<dyn trail_screen_recording::ScreenVideoSoundFiles>,
    ) -> Self {
        Self {
            sounds,
            video: Hub::new(events.screen.clone()),
            geometry: Arc::default(),
            held_buttons: Mutex::default(),
            app,
            closed: control.ended().child_token(),
            control,
            events,
            generation,
            sequence: Arc::new(AtomicU64::new(1)),
            clock,
        }
    }

    pub(super) async fn read_elements(
        &self,
        point: Option<trail_runtime::NormalizedPoint>,
    ) -> TrailResult<(PlatformPerceptionObservation, Option<usize>)> {
        self.ready()?;
        let (surface, hit) = self.control.inspect(point).await?;
        Ok((self.owned(surface.observation)?, hit))
    }

    pub(super) fn ready(&self) -> TrailResult<()> {
        if self.closed.is_cancelled() { Err(disconnected()) } else { Ok(()) }
    }

    /// A reading of the screen, under the name of who is on it.
    fn owned(&self, mut observation: PlatformPerceptionObservation) -> TrailResult<PlatformPerceptionObservation> {
        self.require_app(&observation.application_id)?;
        self.geometry.record(observation.geometry);
        self.front().clone_into(&mut observation.application_id);
        Ok(observation)
    }

    fn home(&self) -> Option<&'static str> {
        self.control.supports(super::Feature::HomeScreen).then_some(HOME)
    }

    fn front(&self) -> &str {
        self.home().filter(|_| self.events.background.load(Ordering::Acquire)).unwrap_or(&self.app)
    }

    pub(super) fn require_front(&self, app: &str) -> TrailResult<()> {
        self.ready()?;
        let front = self.front();
        if app == front {
            return Ok(());
        }
        if app != self.app && app != HOME {
            return self.require_app(app);
        }
        Err(TrailError::new(TrailErrorCode::ApplicationNotForeground, "The app is not in front.")
            .detail("expected", app)
            .detail("observed", front))
    }

    pub(super) fn require_app(&self, app: &str) -> TrailResult<()> {
        self.ready()?;
        if app != self.app {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationNotInstalled,
                "This instance runs a different application.",
            ));
        }
        Ok(())
    }
}

impl Capabilities for Connection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<Self>(|| self.clone());
        if self.control.supports(super::Feature::Rotate) {
            request.offer::<dyn trail_device::DeviceOrientationConnection>(|| self.clone());
        }
        if self.control.supports(super::Feature::Fold) {
            request
                .offer::<dyn trail_device::DeviceFoldConnection>(|| self.clone())
                .offer::<dyn trail_device::DeviceFoldChangeObserving>(|| self.clone());
        }
        if self.control.supports_video() {
            request
                .offer::<dyn ScreenStreamOutputConnection>(|| self.clone())
                .offer::<dyn ScreenVideoConnection>(|| self.clone());
        }
        request
            .offer::<dyn ScreenOutputConnection>(|| self.clone())
            .offer::<dyn trail_device::ApplicationInventoryChangeObserving>(|| self.clone())
            .offer::<dyn trail_device::RegionalSettingsChangeObserving>(|| self.clone())
            .offer::<dyn trail_device::DeviceLocationChangeObserving>(|| self.clone())
            .offer::<dyn trail_device::SystemSettingsChangeObserving>(|| self.clone())
            .offer::<dyn trail_device::RuntimePermissionChangeObserving>(|| self.clone())
            .offer::<dyn ScreenContentChangeObserving>(|| self.clone())
            .offer::<dyn ScreenGeometryChangeObserving>(|| self.clone())
            .offer::<dyn VisualOutputConnection>(|| self.clone())
            .offer::<dyn PerceptionOutputConnection>(|| self.clone())
            .offer::<dyn InputConnection>(|| self.clone())
            .offer::<dyn trail_runtime::ElementObservationConnection>(|| self.clone())
            .offer::<dyn ApplicationContextConnection>(|| self.clone())
            .offer::<dyn ApplicationConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for Connection {
    async fn ping(&self) -> TrailResult<()> {
        self.ready()?;
        self.screen_geometry().await.map(|_| ())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.closed.cancel();
        self.video.stop().await;
        SessionTeardownReport::new(true, vec![])
    }
}

#[async_trait]
impl ApplicationContextConnection for Connection {
    fn fixed_application_id(&self) -> Option<&str> {
        Some(&self.app)
    }

    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        self.ready()?;
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let closed = self.closed.child_token();
        let subscription = closed.clone();
        sender.on_termination(move |_| subscription.cancel());
        let events = self.events.clone();
        let mut activity = events.application.changes(None);
        let (app, home, generation) = (self.app.clone(), self.home(), self.generation);
        let (sequence, clock) = (self.sequence.clone(), self.clock.clone());
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = closed.cancelled() => break,
                    changed = activity.next() => {
                        if changed.is_none() { break; }
                        sender.send(events.observation(&app, home, generation, &sequence, &clock));
                    }
                }
            }
            sender.finish();
        });
        Ok(stream)
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        self.ready()?;
        self.events.observation(&self.app, self.home(), self.generation, &self.sequence, &self.clock)
    }
}

impl super::SimulationEvents {
    fn observation(
        &self,
        app: &str,
        home: Option<&str>,
        generation: u64,
        sequence: &AtomicU64,
        clock: &SharedClock,
    ) -> TrailResult<ApplicationContextObservation> {
        let surface = if self.background.load(Ordering::Acquire) {
            ApplicationSurface::Home
        } else {
            ApplicationSurface::Application(app.to_owned())
        };
        ApplicationContextObservation::new(ApplicationContextFields {
            surface,
            visible_application_ids: None,
            evidence: None,
            run_state: None,
            home_application_id: home.map(str::to_owned),
            generation,
            sequence: sequence.fetch_add(1, Ordering::Relaxed),
            observed_at_monotonic_nanoseconds: clock.now(),
        })
    }
}

#[async_trait]
impl PerceptionOutputConnection for Connection {
    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.require_front(&request.application_id)?;
        self.owned(self.control.tree().await?.observation)
    }
}

#[async_trait]
impl ScreenStreamOutputConnection for Connection {
    async fn open_screen_stream(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.ready()?;
        self.screen_subscription(Consumer::Mirror).await
    }
}

impl Connection {
    async fn screen_subscription(&self, consumer: Consumer) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.video
            .subscribe(
                consumer,
                self.control.clone(),
                self.closed.child_token(),
                self.clock.clone(),
                self.geometry.clone(),
            )
            .await
    }
}

#[async_trait]
impl ScreenVideoConnection for Connection {
    async fn start_screen_video(
        &self,
        request: ScreenVideoRequest,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>> {
        self.ready()?;
        let subscription = self.screen_subscription(Consumer::Recorder).await?;
        let mut start = EncodedScreenVideoStart::new(request, subscription, self.clock.clone());
        if start.request.sound && self.sounds.records_sound() {
            start.sounds = super::audio::prepare(&*self.control, self.sounds.clone()).await;
        }
        Ok(EncodedScreenVideoRecorder::start(start).await?)
    }
}

#[async_trait]
impl trail_device::ApplicationInventoryChangeObserving for Connection {
    async fn application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        self.ready()?;
        Ok(self.events.application.changes(None))
    }
}

#[async_trait]
impl trail_device::RegionalSettingsChangeObserving for Connection {
    async fn regional_settings_changes(&self) -> TrailResult<EventStream<()>> {
        self.ready()?;
        Ok(self.events.regional.changes(None))
    }
}

#[async_trait]
impl trail_device::DeviceLocationChangeObserving for Connection {
    async fn device_location_changes(&self) -> TrailResult<EventStream<()>> {
        self.ready()?;
        Ok(self.events.location.changes(None))
    }
}

#[async_trait]
impl trail_device::SystemSettingsChangeObserving for Connection {
    async fn system_settings_changes(&self) -> TrailResult<EventStream<()>> {
        self.ready()?;
        Ok(self.events.accessibility.changes(None))
    }
}

#[async_trait]
impl trail_device::RuntimePermissionChangeObserving for Connection {
    async fn runtime_permission_changes(&self) -> TrailResult<EventStream<()>> {
        self.ready()?;
        Ok(self.events.permissions.changes(None))
    }
}

#[async_trait]
impl ScreenContentChangeObserving for Connection {
    async fn screen_content_changes(&self) -> TrailResult<EventStream<()>> {
        self.ready()?;
        Ok(self.events.screen.changes(None))
    }
}

#[async_trait]
impl ScreenGeometryChangeObserving for Connection {
    async fn screen_geometry_changes(&self) -> TrailResult<EventStream<()>> {
        self.ready()?;
        Ok(self.geometry.subscribe())
    }
}

#[async_trait]
impl ScreenOutputConnection for Connection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.ready()?;
        let geometry = self.control.geometry().await?;
        self.ready()?;
        self.geometry.record(geometry);
        Ok(geometry)
    }

    async fn capture_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        self.ready()?;
        let image = self.control.screenshot().await?;
        self.ready()?;
        self.geometry.record_frame(image.screenshot.geometry);
        Ok(image.screenshot)
    }
}

struct VisualSamples {
    geometry: Arc<GeometryFeed>,
    control: Arc<dyn InstanceControl>,
    clock: SharedClock,
    closed: CancellationToken,
    epoch: ScreenStreamEpoch,
    sequence: AtomicU64,
}

#[async_trait]
impl VisualOutputConnection for Connection {
    async fn open_visual_observation(&self) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        self.ready()?;
        Ok(Box::new(VisualSamples {
            geometry: self.geometry.clone(),
            control: self.control.clone(),
            clock: self.clock.clone(),
            closed: self.closed.child_token(),
            epoch: ScreenStreamEpoch::new(self.generation)?,
            sequence: AtomicU64::new(1),
        }))
    }
}

#[async_trait]
impl PlatformVisualObservationSubscription for VisualSamples {
    async fn latest(&self) -> TrailResult<PlatformVisualSample> {
        let image = tokio::select! {
            biased;
            _ = self.closed.cancelled() => return Err(disconnected()),
            result = self.control.screenshot() => result?,
        };
        if self.closed.is_cancelled() {
            return Err(disconnected());
        }
        self.geometry.record_frame(image.screenshot.geometry);
        let pixels = &image.pixels;
        let w = visual_observation_limits::SAMPLE_WIDTH;
        let h = visual_observation_limits::SAMPLE_HEIGHT;
        let mut luma = Vec::with_capacity(w * h);
        for y in 0..h {
            let sy = (2 * y + 1) * pixels.height() as usize / (2 * h);
            for x in 0..w {
                let sx = (2 * x + 1) * pixels.width() as usize / (2 * w);
                let [r, g, b, _] = pixels.get_pixel(sx as u32, sy as u32).0.map(u16::from);
                luma.push(((54 * r + 183 * g + 19 * b) >> 8) as u8);
            }
        }
        PlatformVisualSample::new(
            self.epoch,
            self.sequence.fetch_add(1, Ordering::Relaxed),
            self.clock.now(),
            image.screenshot.geometry,
            luma,
        )
    }

    fn cancel(&self) {
        self.closed.cancel();
    }
}

mod fold;
mod input;

#[async_trait]
impl trail_device::DeviceOrientationConnection for Connection {
    async fn set_device_orientation(&self, orientation: trail_runtime::DevicePhysicalOrientation) -> TrailResult<()> {
        self.require_feature(super::Feature::Rotate)?;
        self.control.orient(orientation).await?;
        self.events.fold.notify_all();
        self.events.screen.notify_all();
        self.video.refresh_configuration().await;
        self.screen_geometry().await?;
        Ok(())
    }
}

#[async_trait]
impl ApplicationConnection for Connection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        Ok(vec![self.application_details(&self.app, false).await?.application])
    }

    async fn application_icon(&self, app: &str) -> TrailResult<ApplicationIcon> {
        self.require_app(app)?;
        if let Some(icon) = self.control.application().and_then(|value| value.icon.as_ref()) {
            return Ok(icon.clone());
        }
        ApplicationIcon::unavailable(app, trail_application::ApplicationIconUnavailableReason::IconNotDeclared)
    }
    async fn install_application(&self, _: &Path) -> TrailResult<Option<String>> {
        Err(unavailable("instance_install"))
    }
    async fn uninstall_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_uninstall"))
    }
    async fn launch_application(&self, app: &str, options: ApplicationLaunchOptions) -> TrailResult<()> {
        self.require_app(app)?;
        if !options.arguments.is_empty() {
            return Err(unavailable("instance_launch_arguments"));
        }
        if options.relaunch {
            self.require_feature(super::Feature::Relaunch)?;
            self.control.relaunch().await?;
            self.events.did_relaunch();
        } else {
            self.require_feature(super::Feature::Activate)?;
            self.control.activate().await?;
            self.events.activity(false);
        }
        Ok(())
    }
    async fn activate_application(&self, app: &str) -> TrailResult<()> {
        self.require_app(app)?;
        self.require_feature(super::Feature::Activate)?;
        self.control.activate().await?;
        self.events.activity(false);
        Ok(())
    }
    async fn terminate_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_terminate"))
    }
    async fn reset_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_reset"))
    }
    async fn application_details(&self, app: &str, _: bool) -> TrailResult<ApplicationDetails> {
        self.require_app(app)?;
        if let Some(details) = self.control.application().and_then(|value| value.details.as_ref()) {
            if details.application.application_id != app {
                return Err(super::invalid_reply("instance_application_id"));
            }
            return Ok(details.clone());
        }
        Ok(ApplicationDetails::new(InstalledApplication::new(app, app, false, None, None, None)?))
    }
    async fn clear_application_data(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_clear_data"))
    }
    async fn export_application(&self, _: &str, _: &Path) -> TrailResult<Vec<PathBuf>> {
        Err(unavailable("instance_export"))
    }
    async fn open_application_url(&self, url: &str) -> TrailResult<()> {
        self.require_feature(super::Feature::Link)?;
        if url.is_empty() || url.len() > 2048 || url.chars().any(|c| c.is_control() || c.is_whitespace()) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Use a URL of at most 2048 bytes without spaces or control characters.",
            ));
        }
        self.control.open_url(url).await?;
        self.events.activity(false);
        Ok(())
    }
}
