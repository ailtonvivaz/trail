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
use trail_device::ScreenGeometryChangeObserving;
use trail_runtime::{
    ApplicationContextFields, ApplicationContextObservation, ApplicationSurface, DeviceSessionConnection,
    ElementGrounding, GroundedElement, InputConnection, InputResolution, InputResolutionMethod, NormalizedPoint,
    PerceptionOutputConnection, PerceptionRequest, PerformedTouch, PhysicalInputAction, PlatformActionResult,
    PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest, PlatformPerceptionObservation,
    PlatformScreenshot, ScreenGeometry, ScreenOutputConnection, SessionTeardownReport,
};

use super::{
    InstanceControl, Surface, disconnected,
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

pub(crate) struct Connection {
    video: Hub,
    geometry: Arc<GeometryFeed>,
    app: String,
    control: Arc<dyn InstanceControl>,
    generation: u64,
    sequence: AtomicU64,
    closed: CancellationToken,
    clock: SharedClock,
}

impl Connection {
    pub(crate) fn new(app: String, control: Arc<dyn InstanceControl>, generation: u64, clock: SharedClock) -> Self {
        Self {
            video: Hub::default(),
            geometry: Arc::default(),
            app,
            closed: control.ended().child_token(),
            control,
            generation,
            sequence: AtomicU64::new(1),
            clock,
        }
    }

    fn ready(&self) -> TrailResult<()> {
        if self.closed.is_cancelled() { Err(disconnected()) } else { Ok(()) }
    }

    fn require_app(&self, app: &str) -> TrailResult<()> {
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
        if self.control.supports_video() {
            request
                .offer::<dyn ScreenStreamOutputConnection>(|| self.clone())
                .offer::<dyn ScreenVideoConnection>(|| self.clone());
        }
        request
            .offer::<dyn ScreenOutputConnection>(|| self.clone())
            .offer::<dyn ScreenGeometryChangeObserving>(|| self.clone())
            .offer::<dyn VisualOutputConnection>(|| self.clone())
            .offer::<dyn PerceptionOutputConnection>(|| self.clone())
            .offer::<dyn InputConnection>(|| self.clone())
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
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        self.ready()?;
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let closed = self.closed.child_token();
        let subscription = closed.clone();
        sender.on_termination(move |_| subscription.cancel());
        tokio::spawn(async move {
            closed.cancelled().await;
            sender.finish();
        });
        Ok(stream)
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        self.ready()?;
        ApplicationContextObservation::new(ApplicationContextFields {
            surface: ApplicationSurface::Application(self.app.clone()),
            visible_application_ids: None,
            evidence: None,
            run_state: None,
            home_application_id: None,
            generation: self.generation,
            sequence: self.sequence.fetch_add(1, Ordering::Relaxed),
            observed_at_monotonic_nanoseconds: self.clock.now(),
        })
    }
}

#[async_trait]
impl PerceptionOutputConnection for Connection {
    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.require_app(&request.application_id)?;
        let observation = self.control.tree().await?.observation;
        self.require_app(&observation.application_id)?;
        self.geometry.record(observation.geometry);
        Ok(observation)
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
        let start = EncodedScreenVideoStart::new(request, subscription, self.clock.clone());
        Ok(EncodedScreenVideoRecorder::start(start).await?)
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

fn not_actionable() -> TrailError {
    TrailError::new(
        TrailErrorCode::TargetNotActionable,
        "The app control changed or is not actionable. Read the screen again.",
    )
}

/// Do not apply an old grounding to a moved or covered control. Use the geometry of the fresh
/// observation and let the engine fence the final dispatch with its own revision.
fn checked_point(surface: &Surface, element: &GroundedElement) -> TrailResult<NormalizedPoint> {
    let observation = &surface.observation;
    let signature = &element.signature;
    let frame = signature.frame_in_screen_points;
    let mut matches = observation.nodes.iter().filter(|node| {
        node.role == signature.role
            && node.frame_in_screen_points == frame
            && node.platform_role == signature.platform_role
            && node.accessibility_identifier == signature.accessibility_identifier
            && node.label == signature.label
            && node.value == signature.value
    });
    let current = matches.next().ok_or_else(not_actionable)?;
    if matches.next().is_some() || observation.truncated || !element.enabled || !current.enabled || frame.is_empty() {
        return Err(not_actionable());
    }
    let (x, y) = current
        .activation_point_in_screen_points
        .map(|p| (p.x, p.y))
        .unwrap_or((frame.x + frame.width * 0.5, frame.y + frame.height * 0.5));
    let viewport = observation.geometry.viewport_in_screen_points;
    let point = NormalizedPoint::new((x - viewport.x) / viewport.width, (y - viewport.y) / viewport.height)
        .map_err(|_| not_actionable())?;
    if point.x >= 1.0 || point.y >= 1.0 {
        return Err(not_actionable());
    }
    Ok(point)
}

#[async_trait]
impl InputConnection for Connection {
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Runtime
    }

    async fn perform_interactive_pointer(&self, event: trail_runtime::InteractivePointerEvent) -> TrailResult<()> {
        self.ready()?;
        if event.contacts.len() != 1 {
            return Err(unavailable("instance_multiple_contacts"));
        }
        self.control.pointer(event).await
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.ready()?;
        let start = self.clock.now();
        if let PlatformInputAction::Physical(PhysicalInputAction::TypeFocused { text }) = &request.action {
            self.control.type_focused(text).await?;
            return Ok(PlatformActionResult {
                resolution: None,
                resolution_nanoseconds: 0,
                dispatch_nanoseconds: self.clock.now().saturating_sub(start),
                touches: vec![],
            });
        }
        let mut resolution = match &request.action {
            PlatformInputAction::Physical(PhysicalInputAction::Tap { .. }) => {
                InputResolution::new(InputResolutionMethod::ExplicitPoint)
            }
            PlatformInputAction::Element(PlatformElementInputAction::Tap { application_id, target }) => {
                self.require_app(application_id)?;
                let mut resolution = InputResolution::new(InputResolutionMethod::LiveResolvedPoint);
                resolution.target = Some(target.clone());
                resolution
            }
            _ => return Err(unavailable("instance_input_unsupported")),
        };
        let surface = self.control.tree().await?;
        self.require_app(&surface.observation.application_id)?;
        self.geometry.record(surface.observation.geometry);
        let point = match request.action {
            PlatformInputAction::Physical(PhysicalInputAction::Tap { point }) => point,
            _ => {
                let element = request.grounding.as_deref().ok_or_else(not_actionable)?;
                resolution.frame_in_screen_points = Some(element.signature.frame_in_screen_points);
                checked_point(&surface, element)?
            }
        };
        resolution.point = Some(point);
        resolution.geometry = Some(surface.observation.geometry.clone());
        let dispatch = self.clock.now();
        self.control.tap(&surface, point).await?;
        Ok(PlatformActionResult {
            resolution: Some(resolution),
            resolution_nanoseconds: dispatch.saturating_sub(start),
            dispatch_nanoseconds: self.clock.now().saturating_sub(dispatch),
            touches: vec![PerformedTouch::tap(point, 0)],
        })
    }
}

#[async_trait]
impl ApplicationConnection for Connection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        self.ready()?;
        let name = self.control.application().and_then(super::InstanceApplication::display_name).unwrap_or(&self.app);
        Ok(vec![InstalledApplication::new(&self.app, name, false, None, None, None)?])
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
    async fn launch_application(&self, _: &str, _: ApplicationLaunchOptions) -> TrailResult<()> {
        Err(unavailable("instance_launch"))
    }
    async fn activate_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_activate"))
    }
    async fn terminate_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_terminate"))
    }
    async fn reset_application(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_reset"))
    }
    async fn application_details(&self, _: &str, _: bool) -> TrailResult<ApplicationDetails> {
        Err(unavailable("instance_details"))
    }
    async fn clear_application_data(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_clear_data"))
    }
    async fn export_application(&self, _: &str, _: &Path) -> TrailResult<Vec<PathBuf>> {
        Err(unavailable("instance_export"))
    }
    async fn open_application_url(&self, _: &str) -> TrailResult<()> {
        Err(unavailable("instance_url"))
    }
}
