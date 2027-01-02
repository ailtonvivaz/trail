//! What the Session offers the Runtime, each a thin way into the module that does it.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use trail_application::{
    ApplicationConnection, ApplicationContextConnection, ApplicationContextHeartbeat,
    ApplicationContextObservationStream, ApplicationDetails, ApplicationIcon, ApplicationLaunchOptions,
    InstalledApplication,
};
use trail_base::{Capabilities, CapabilityRequest, EventStream, TrailResult};
use trail_device::{
    ApplicationInventoryChangeObserving, DeviceFoldChangeObserving, DeviceFoldChangeRequest, DeviceFoldConnection,
    DeviceFoldDrive, DeviceFoldState, DeviceOrientationConnection, RegionalSettingsChangeObserving,
    ScreenContentChangeObserving, ScreenGeometryChangeObserving,
};
use trail_ios_applications::{IosSimulatorApplicationInventoryWatcher, IosSimulatorRegionalWatcher};
use trail_ios_simulator_tools::IosScreenReaderConnection;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{
    ApplicationContextObservation, DeviceFrameOutputConnection, DevicePhysicalOrientation, DeviceSessionConnection,
    ElementCoverage, ElementGrounding, ElementObservationConnection, GroundedElement, HardwareButton,
    HardwareButtonPhase, InputConnection, InteractivePointerEvent, LiveScreenFrame, LiveScreenFrameConnection,
    PerceptionOutputConnection, PerceptionRequest, PerceptionScope, PlatformActionResult, PlatformDeviceFrame,
    PlatformInputActionRequest, PlatformPerceptionObservation, PlatformScreenVideoRecording, PlatformScreenshot,
    PlatformVisualObservationSubscription, RuntimeShutdownPreparingConnection, ScreenGeometry, ScreenOutputConnection,
    ScreenReaderStateConnection, ScreenVideoConnection, ScreenVideoRequest, SessionTeardownReport,
    VisualOutputConnection,
};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamOutputConnection};

use super::{IosSimulatorSessionConnection, locked};

impl Capabilities for IosSimulatorSessionConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn LiveScreenFrameConnection>(|| self.clone())
            .offer::<dyn DeviceSessionConnection>(|| self.clone())
            .offer::<dyn ApplicationConnection>(|| self.clone())
            .offer::<dyn ApplicationContextConnection>(|| self.clone())
            .offer::<dyn ApplicationInventoryChangeObserving>(|| self.clone())
            .offer::<dyn DeviceFoldChangeObserving>(|| self.clone())
            .offer::<dyn DeviceFoldConnection>(|| self.clone())
            .offer::<dyn DeviceFrameOutputConnection>(|| self.clone())
            .offer::<dyn DeviceOrientationConnection>(|| self.clone())
            .offer::<dyn ElementObservationConnection>(|| self.clone())
            .offer::<dyn InputConnection>(|| self.clone())
            .offer::<dyn IosScreenReaderConnection>(|| self.clone())
            .offer::<dyn PerceptionOutputConnection>(|| self.clone())
            .offer::<dyn RegionalSettingsChangeObserving>(|| self.clone())
            .offer::<dyn RuntimeShutdownPreparingConnection>(|| self.clone())
            .offer::<dyn ScreenContentChangeObserving>(|| self.clone())
            .offer::<dyn ScreenGeometryChangeObserving>(|| self.clone())
            .offer::<dyn ScreenOutputConnection>(|| self.clone())
            .offer::<dyn ScreenReaderStateConnection>(|| self.clone())
            .offer::<dyn ScreenStreamOutputConnection>(|| self.clone())
            .offer::<dyn ScreenVideoConnection>(|| self.clone())
            .offer::<dyn VisualOutputConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for IosSimulatorSessionConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.ping_host().await
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.shut_down().await
    }
}

#[async_trait]
impl ScreenOutputConnection for IosSimulatorSessionConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.current_screen_geometry().await
    }

    async fn capture_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        self.take_screenshot().await
    }
}

#[async_trait]
impl LiveScreenFrameConnection for IosSimulatorSessionConnection {
    async fn live_screen_frame(&self, geometry: ScreenGeometry) -> TrailResult<LiveScreenFrame> {
        self.require_available()?;
        let frame = self.screenshot_provider.live_frame(geometry).await?;
        self.require_available()?;
        Ok(frame)
    }
}

#[async_trait]
impl DeviceFrameOutputConnection for IosSimulatorSessionConnection {
    /// The physical shell artwork, from the same geometry that fences screen output.
    async fn resolve_device_frame(&self) -> TrailResult<Option<PlatformDeviceFrame>> {
        let geometry = self.current_screen_geometry().await?;
        self.require_available()?;
        self.device_frame_resolver.resolve(&geometry).await
    }
}

#[async_trait]
impl PerceptionOutputConnection for IosSimulatorSessionConnection {
    fn perception_scope(&self) -> PerceptionScope {
        PerceptionScope::ForegroundSurface
    }

    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.read_perception(request).await
    }
}

#[async_trait]
impl ElementObservationConnection for IosSimulatorSessionConnection {
    async fn element_coverage(&self, grounding: &GroundedElement) -> TrailResult<Option<ElementCoverage>> {
        self.coverage_of(grounding).await
    }
}

#[async_trait]
impl InputConnection for IosSimulatorSessionConnection {
    /// Element input is grounded by the Runtime in the Perception snapshot, which on iOS is the
    /// same host accessibility tree the tap acts on.
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Runtime
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> TrailResult<PlatformActionResult> {
        self.perform_input_request(request).await
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        self.interactive_pointer(&event).await
    }

    async fn perform_hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        self.hardware_button(button, phase).await
    }
}

#[async_trait]
impl ScreenStreamOutputConnection for IosSimulatorSessionConnection {
    async fn open_screen_stream(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.require_available()?;
        self.attach_display_observer().await?;
        let geometry = self.current_screen_geometry().await?;
        self.require_available()?;
        self.stream_hub.open_screen_stream(geometry)
    }
}

#[async_trait]
impl ScreenVideoConnection for IosSimulatorSessionConnection {
    async fn start_screen_video(
        &self,
        request: ScreenVideoRequest,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>> {
        self.require_available()?;
        self.attach_display_observer().await?;
        let geometry = self.current_screen_geometry().await?;
        self.require_available()?;
        let sound_of = request.sound.then(|| self.udid());
        let recording = self.stream_hub.open_clip(geometry, &request.directory, sound_of)?;
        if !self.is_multi_panel().await? {
            return Ok(recording);
        }
        // The hinge goes on the timeline, starting with its reading now, so the 3D export folds the
        // device as it was folded.
        let hub = self.stream_hub.clone();
        let observed = match self.fold_controller().await {
            Ok(fold) => fold.observe_hinge(Arc::new(move |degrees| hub.record_hinge(degrees))).await,
            Err(error) => Err(error),
        };
        if let Err(error) = observed {
            // The clip is open and its sound tap is running: close both before the failure goes up.
            LOG.debug(
                "Screen video start failed after the clip opened; stopping it",
                &[("cause", LogValue::error(&error))],
            );
            recording.stop().await;
            return Err(error);
        }
        Ok(recording)
    }
}

#[async_trait]
impl VisualOutputConnection for IosSimulatorSessionConnection {
    async fn open_visual_observation(&self) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        let geometry = self.frame_geometry().await?;
        self.stream_hub.open_visual_observation(geometry)
    }
}

impl IosSimulatorSessionConnection {
    /// The geometry to read frames with, the lit panel followed on a multi-panel device.
    async fn frame_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.require_available()?;
        if self.is_multi_panel().await? {
            self.attach_lit_panel_observer().await?;
        }
        let geometry = self.current_screen_geometry().await?;
        self.require_available()?;
        Ok(geometry)
    }
}

#[async_trait]
impl ScreenContentChangeObserving for IosSimulatorSessionConnection {
    /// "What is on screen may have changed": a signal per framebuffer frame, which SimulatorKit
    /// delivers only when the display was redrawn. A still screen sends nothing; an animation sends
    /// every frame, so the observer spaces its reads.
    async fn screen_content_changes(&self) -> TrailResult<EventStream<()>> {
        let geometry = self.frame_geometry().await?;
        self.stream_hub.open_frame_changes(geometry)
    }
}

#[async_trait]
impl ScreenGeometryChangeObserving for IosSimulatorSessionConnection {
    async fn screen_geometry_changes(&self) -> TrailResult<EventStream<()>> {
        self.geometry_changes().await
    }
}

#[async_trait]
impl RegionalSettingsChangeObserving for IosSimulatorSessionConnection {
    /// The Simulator's global preferences changing (Settings), watched on the host.
    async fn regional_settings_changes(&self) -> TrailResult<EventStream<()>> {
        Ok(IosSimulatorRegionalWatcher::changes(self.udid()))
    }
}

#[async_trait]
impl ApplicationInventoryChangeObserving for IosSimulatorSessionConnection {
    /// The Simulator's bundle folder changing (an app installed or removed, by Trail, `simctl` or
    /// Xcode), watched on the host.
    async fn application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        Ok(IosSimulatorApplicationInventoryWatcher::changes(self.udid()))
    }
}

#[async_trait]
impl DeviceOrientationConnection for IosSimulatorSessionConnection {
    async fn set_device_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        self.hold_orientation(orientation).await
    }
}

/// Fold reads and changes run on the host CoreDevice client.
#[async_trait]
impl DeviceFoldConnection for IosSimulatorSessionConnection {
    async fn fold_state(&self) -> TrailResult<DeviceFoldState> {
        self.require_available()?;
        let state = self.fold_controller().await?.state().await?;
        self.require_available()?;
        Ok(state)
    }

    async fn change_fold(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState> {
        self.require_available()?;
        let changed = self.fold_controller().await?.change(request).await;
        // The hinge may have moved even when the change fails: the stream re-resolves the lit panel
        // either way (the geometry observer also pushes every settled change).
        self.stream_hub.invalidate_active_display();
        let state = changed?;
        self.require_available()?;
        Ok(state)
    }

    async fn drive_fold(&self, drive: DeviceFoldDrive) -> TrailResult<()> {
        self.require_available()?;
        self.fold_controller().await?.drive(drive).await?;
        self.require_available()
    }
}

#[async_trait]
impl DeviceFoldChangeObserving for IosSimulatorSessionConnection {
    /// The host fold controller's change signal (CoreDevice hinge, display and motion readings, and
    /// this Session's own changes); it ends when the controller closes with the Session.
    async fn fold_changes(&self) -> TrailResult<EventStream<()>> {
        self.require_available()?;
        self.fold_controller().await?.changes().await
    }
}

#[async_trait]
impl ApplicationContextConnection for IosSimulatorSessionConnection {
    async fn observe_application_context(&self) -> TrailResult<ApplicationContextObservationStream> {
        self.application_context_provider.observe()
    }

    async fn reconcile_application_context(&self) -> TrailResult<ApplicationContextObservation> {
        self.application_context_provider.reconcile().await
    }

    /// Both come from FrontBoard's log: followed live, and read back with a `log show` in the guest
    /// that takes over a second of processor.
    fn application_context_heartbeat(&self) -> ApplicationContextHeartbeat {
        ApplicationContextHeartbeat::RarerWhenQuiet
    }
}

#[async_trait]
impl ApplicationConnection for IosSimulatorSessionConnection {
    async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        self.require_available()?;
        self.application_provider.list_installed_applications().await
    }

    async fn is_application_installed(&self, application_id: &str) -> TrailResult<bool> {
        self.require_available()?;
        self.application_provider.is_application_installed(application_id).await
    }

    async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        self.require_available()?;
        self.application_provider.application_icon(application_id).await
    }

    async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>> {
        self.require_available()?;
        self.application_provider.install_application(bundle).await
    }

    async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_available()?;
        self.application_provider.uninstall_application(application_id).await
    }

    async fn launch_application(&self, application_id: &str, options: ApplicationLaunchOptions) -> TrailResult<()> {
        self.require_available()?;
        locked(&self.cover_age).clear();
        self.application_provider.launch_application(application_id, options).await
    }

    async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_available()?;
        self.application_provider.activate_application(application_id).await
    }

    async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_available()?;
        self.application_provider.terminate_application(application_id).await
    }

    async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_available()?;
        self.application_provider.reset_application(application_id).await
    }

    async fn application_details(
        &self,
        application_id: &str,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        self.require_available()?;
        self.application_provider.application_details(application_id, include_data_size).await
    }

    async fn clear_application_data(&self, application_id: &str) -> TrailResult<()> {
        self.require_available()?;
        self.application_provider.clear_application_data(application_id).await
    }

    async fn export_application(&self, application_id: &str, directory: &Path) -> TrailResult<Vec<PathBuf>> {
        self.require_available()?;
        self.application_provider.export_application(application_id, directory).await
    }

    async fn perform_notification(
        &self,
        operation: &trail_application::NotificationOperation,
    ) -> TrailResult<Option<bool>> {
        self.require_available()?;
        self.application_provider.perform_notification(operation).await
    }

    async fn open_application_url(&self, url: &str) -> TrailResult<()> {
        self.require_available()?;
        self.application_provider.open_url(url).await
    }
}
