//! What the Session offers the Runtime and the tools, each a thin way into the module that does it.

use std::sync::Arc;

use async_trait::async_trait;
use trail_application::{ApplicationConnection, ApplicationContextConnection};
use trail_base::{Buffering, Capabilities, CapabilityRequest, EventStream, OwnedTask, TrailResult, event_stream};
use trail_device::{
    ApplicationInventoryChangeObserving, DeviceLockChangeObserving, DeviceLockConnection, DeviceLockState,
    DeviceOrientationConnection, DeviceRestoring, RegionalSettingsChangeObserving, ScreenContentChangeObserving,
    ScreenGeometryChangeObserving, SystemSettingsChangeObserving,
};
use trail_ios_device_accessibility::{IosDeviceAccessibilityServiceRestarting, IosDeviceAccessibilityTreeConnection};
use trail_ios_device_contracts::{IosDeviceCrashConnection, IosDeviceLogsConnection, IosDeviceStateToolsConnection};
use trail_runtime::{
    DeviceFrameOutputConnection, DeviceSessionConnection, ElementObservationConnection, InputConnection,
    PerceptionOutputConnection, PlatformDeviceFrame, PlatformScreenshot, ScreenGeometry, ScreenOutputConnection,
    ScreenReaderStateConnection, ScreenVideoConnection, SessionConnectionContext, SessionContextBindingConnection,
    SessionTeardownReport,
};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamOutputConnection};

use super::IosDeviceSessionConnection;

impl Capabilities for IosDeviceSessionConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn DeviceSessionConnection>(|| self.clone())
            .offer::<dyn ApplicationConnection>(|| self.clone())
            .offer::<dyn ApplicationContextConnection>(|| self.clone())
            .offer::<dyn ApplicationInventoryChangeObserving>(|| self.clone())
            .offer::<dyn DeviceFrameOutputConnection>(|| self.clone())
            .offer::<dyn DeviceLockConnection>(|| self.clone())
            .offer::<dyn DeviceLockChangeObserving>(|| self.clone())
            .offer::<dyn DeviceOrientationConnection>(|| self.clone())
            .offer::<dyn DeviceRestoring>(|| self.clone())
            .offer::<dyn ElementObservationConnection>(|| self.clone())
            .offer::<dyn InputConnection>(|| self.clone())
            .offer::<dyn IosDeviceAccessibilityServiceRestarting>(|| self.clone())
            .offer::<dyn IosDeviceAccessibilityTreeConnection>(|| self.clone())
            .offer::<dyn IosDeviceCrashConnection>(|| self.clone())
            .offer::<dyn IosDeviceLogsConnection>(|| self.clone())
            .offer::<dyn IosDeviceStateToolsConnection>(|| self.clone())
            .offer::<dyn PerceptionOutputConnection>(|| self.clone())
            .offer::<dyn RegionalSettingsChangeObserving>(|| self.clone())
            .offer::<dyn ScreenContentChangeObserving>(|| self.clone())
            .offer::<dyn ScreenGeometryChangeObserving>(|| self.clone())
            .offer::<dyn ScreenOutputConnection>(|| self.clone())
            .offer::<dyn ScreenReaderStateConnection>(|| self.clone())
            .offer::<dyn ScreenStreamOutputConnection>(|| self.clone())
            .offer::<dyn ScreenVideoConnection>(|| self.clone())
            .offer::<dyn SessionContextBindingConnection>(|| self.clone())
            .offer::<dyn SystemSettingsChangeObserving>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for IosDeviceSessionConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.ping_tunnel().await
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.shut_down().await
    }
}

#[async_trait]
impl DeviceLockConnection for IosDeviceSessionConnection {
    async fn device_lock_state(&self) -> DeviceLockState {
        self.lock_state()
    }
}

#[async_trait]
impl DeviceLockChangeObserving for IosDeviceSessionConnection {
    async fn device_lock_changes(&self) -> TrailResult<EventStream<()>> {
        Ok(self.lock_signals.subscribe())
    }
}

impl SessionContextBindingConnection for IosDeviceSessionConnection {
    /// The safety rules answer through the Session from here on.
    fn bind_session(&self, context: SessionConnectionContext) {
        self.session_binding.bind(context);
    }
}

#[async_trait]
impl ScreenOutputConnection for IosDeviceSessionConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.current_screen_geometry().await
    }

    async fn capture_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        self.take_screenshot().await
    }
}

#[async_trait]
impl DeviceFrameOutputConnection for IosDeviceSessionConnection {
    /// The live shell, drawn for the screen geometry the Session reads now. `None` when the
    /// device's model has no DeviceKit chrome.
    async fn resolve_device_frame(&self) -> TrailResult<Option<PlatformDeviceFrame>> {
        let Some(resolver) = &self.device_frame_resolver else { return Ok(None) };
        let geometry = self.current_screen_geometry().await?;
        resolver.resolve(&geometry).await
    }
}

#[async_trait]
impl ScreenStreamOutputConnection for IosDeviceSessionConnection {
    async fn open_screen_stream(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.require_open()?;
        self.screen_stream.open_screen_stream().await
    }
}

/// A turn by hand is read by the orientation watch while somebody observes the geometry.
#[async_trait]
impl ScreenGeometryChangeObserving for IosDeviceSessionConnection {
    async fn screen_geometry_changes(&self) -> TrailResult<EventStream<()>> {
        self.require_open()?;
        if !self.screen_stream.frames_are_upright() {
            return Ok(self.orientation_watch.changes());
        }
        let mut orientation = self.orientation_watch.changes();
        let mut picture = self.screen_stream.picture_orientation_changes();
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let forwarder = OwnedTask::spawn(async move {
            let turns = async {
                while orientation.next().await.is_some() {
                    relayed.send(());
                }
            };
            let pictures = async {
                while picture.next().await.is_some() {
                    relayed.send(());
                }
            };
            tokio::join!(turns, pictures);
            relayed.finish();
        });
        sender.on_termination(move |_| drop(forwarder));
        Ok(stream)
    }
}
