//! What every inspector read needs first: the app's target on a reachable Metro, or the reason
//! there is none.

use std::sync::Arc;

use futures_util::FutureExt;
use futures_util::future::BoxFuture;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::DeviceCatalog;
use trail_device::DeviceDescriptor;
use trail_react_native::{
    CdpSession, MetroEndpoint, MetroTarget, ReactNativeInspectionState, ReactNativeInspectorError,
    ReactNativeInspectorLocator, ReactNativeInspectorSessions, ReactNativeLocated, ReactNativeStatus,
};
use trail_session::DeviceSessionAccess;
use trail_tools::TrailToolbox;

/// Finds an application's React Native inspector on one Session's device.
pub type LocateReactNative = Arc<dyn Fn(String) -> BoxFuture<'static, TrailResult<ReactNativeLocated>> + Send + Sync>;

/// Opens a debugger session on a target.
pub type ConnectReactNative = Arc<
    dyn Fn(MetroTarget, MetroEndpoint) -> BoxFuture<'static, Result<Arc<dyn CdpSession>, ReactNativeInspectorError>>
        + Send
        + Sync,
>;

/// The React Native apps of the daemon's devices and the debugger sessions Trail holds on them.
#[derive(Clone)]
pub struct DaemonReactNativeInspector {
    toolbox: TrailToolbox,
    device_catalog: Arc<DeviceCatalog>,
    /// One for the daemon: it remembers which physical device each React Native app instance was
    /// proven to run on, so each instance is challenged once.
    locator: ReactNativeInspectorLocator,
    /// One debugger session per app, shared by Logs and Network: a React Native that allows one
    /// debugger would otherwise drop Trail's own sessions.
    sessions: ReactNativeInspectorSessions,
}

impl DaemonReactNativeInspector {
    pub fn new(toolbox: TrailToolbox, device_catalog: Arc<DeviceCatalog>) -> Self {
        Self {
            toolbox,
            device_catalog,
            locator: ReactNativeInspectorLocator::default(),
            sessions: ReactNativeInspectorSessions::default(),
        }
    }

    pub fn sessions(&self) -> &ReactNativeInspectorSessions {
        &self.sessions
    }

    /// A lease on the app's shared inspector session.
    pub fn connecting(&self) -> ConnectReactNative {
        let sessions = self.sessions.clone();
        Arc::new(move |target, endpoint| {
            let sessions = sessions.clone();
            async move { Ok(Arc::new(sessions.lease(&target, &endpoint).await?) as Arc<dyn CdpSession>) }.boxed()
        })
    }

    pub fn locating(&self, access: &DeviceSessionAccess) -> LocateReactNative {
        let (inspector, access) = (self.clone(), access.clone());
        Arc::new(move |application_id| {
            let (inspector, access) = (inspector.clone(), access.clone());
            async move { inspector.locate(&application_id, &access).await }.boxed()
        })
    }

    /// The app's React Native inspector on this device (HTTP only; no debugger session). An app
    /// another debugger took is `displaced` and has no target to attach to until reconnected.
    pub async fn locate(&self, application_id: &str, access: &DeviceSessionAccess) -> TrailResult<ReactNativeLocated> {
        let located = self.locate_ignoring_displacement(application_id, access).await?;
        let displaced = located.status.state == ReactNativeInspectionState::Connected
            && located.target.as_ref().is_some_and(|target| self.sessions.displacement(target).is_some());
        if !displaced {
            return Ok(located);
        }
        let status = ReactNativeStatus { state: ReactNativeInspectionState::Displaced, ..located.status };
        Ok(ReactNativeLocated { status, target: None })
    }

    /// The user asks Trail to read the app again after another debugger took it. Takes nothing by
    /// itself: the next Tool that reads the app opens the session.
    pub async fn reconnect(
        &self,
        application_id: &str,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ReactNativeStatus> {
        let located = self.locate_ignoring_displacement(application_id, access).await?;
        if let Some(target) = &located.target {
            self.sessions.clear_displacement(target);
        }
        Ok(located.status)
    }

    async fn locate_ignoring_displacement(
        &self,
        application_id: &str,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ReactNativeLocated> {
        // An app instance has no system device in the catalog. Never probe
        // other local ports or match its debugger by device name.
        if access.device_id().is_instance() {
            return self.toolbox.locate_app_metro(application_id, access, &self.locator).await;
        }
        let (device, others) = self.device(access.device_id()).await?;
        self.toolbox.locate_react_native(application_id, &device, &others, access, &self.locator).await
    }

    /// The device a React Native target must belong to, and the other devices of its platform (a
    /// Simulator named "iPhone" reports the same name as a physical iPhone's app).
    async fn device(&self, device_id: &DeviceId) -> TrailResult<(DeviceDescriptor, Vec<DeviceDescriptor>)> {
        let mut devices = self.device_catalog.snapshot(false).await.devices;
        let index = devices.iter().position(|device| device.device_id == *device_id).ok_or_else(|| {
            TrailError::new(TrailErrorCode::DeviceNotFound, "The device is not in Trail's device list.")
                .detail("deviceId", device_id.as_str())
        })?;
        let device = devices.remove(index);
        devices.retain(|other| other.platform == device.platform);
        Ok((device, devices))
    }
}

/// The app's target and its Metro, or why the app's JavaScript cannot be read.
pub async fn connected_react_native(
    application_id: &str,
    locate: &LocateReactNative,
) -> TrailResult<(MetroTarget, MetroEndpoint)> {
    let ReactNativeLocated { status, target } = locate(application_id.to_owned()).await?;
    let unavailable = |message: &str| {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
            .detail("applicationId", application_id)
            .detail("reactNativeState", status.state.as_str())
    };
    if status.state == ReactNativeInspectionState::Displaced {
        return Err(unavailable("Another debugger took this app's JavaScript; reconnect to read it again.")
            .detail("reason", "inspector_displaced"));
    }
    match (status.state, target, &status.metro) {
        (ReactNativeInspectionState::Connected, Some(target), Some(metro)) => Ok((target, metro.clone())),
        _ => Err(unavailable("The app's JavaScript cannot be read: no React Native inspector is reachable for it.")),
    }
}
