//! The protected screen a device shows, read through its Session on the host.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDiscoveryProvider, ProtectedScreen, ProtectedScreenConnection, ProtectedScreenCredential,
    ProtectedScreenKind,
};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionClientKind, SessionOperationKind,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{RuntimePolicy, SessionAdapter};

use crate::devices::support::{device_id, owner, runtime_with, started_device};

/// A guest that shows a protected screen, or a platform without such screens (`None`).
struct ProtectingConnection {
    protects: bool,
}

impl Capabilities for ProtectingConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        if self.protects {
            request.offer::<dyn ProtectedScreenConnection>(|| self.clone());
        }
    }
}

#[async_trait]
impl DeviceSessionConnection for ProtectingConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl ProtectedScreenConnection for ProtectingConnection {
    async fn protected_screen(&self) -> TrailResult<Option<ProtectedScreen>> {
        Ok(Some(ProtectedScreen::new(
            ProtectedScreenKind::LockScreen,
            Some(ProtectedScreenCredential::Pin),
            None,
            false,
        )))
    }

    fn capture_shows_protected_screens(&self) -> bool {
        false
    }
}

struct ProtectingAdapter {
    device: DeviceDescriptor,
    protects: bool,
}

impl Capabilities for ProtectingAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for ProtectingAdapter {
    fn adapter_id(&self) -> String {
        "protected-screen-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for ProtectingAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn resolve_device(&self, _device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(Arc::new(ProtectingConnection { protects: self.protects }))
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

#[tokio::test]
async fn a_session_reports_the_protected_screen_and_whether_its_capture_shows_it_and_none_where_nothing_is_protected() {
    for protects in [true, false] {
        let device = started_device(&device_id("protected-screen"), "boot-protected-screen");
        let adapter = Arc::new(ProtectingAdapter { device: device.clone(), protects });
        let runtime = runtime_with(vec![adapter], 0).unwrap().runtime;
        let observation = runtime
            .with_session(
                &device.device_id,
                &owner(SessionClientKind::Test, "protected-screen", "protected.screen", "protected-screen"),
                SessionOperationKind::Change,
                |access| async move { access.protected_screen().await },
            )
            .await
            .unwrap();
        assert_eq!(observation.device_id, device.device_id);
        if protects {
            assert_eq!(
                observation.protected_screen.map(|screen| (screen.kind, screen.credential)),
                Some((ProtectedScreenKind::LockScreen, Some(ProtectedScreenCredential::Pin)))
            );
            assert!(!observation.capture_shows_protected_screens);
        } else {
            // A platform without protected screens: its capture shows everything.
            assert_eq!(observation.protected_screen, None);
            assert!(observation.capture_shows_protected_screens);
        }
        runtime.shutdown().await;
    }
}
