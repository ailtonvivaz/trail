//! Input failures of VoiceOver inside a real Session: which keep it and which retire it.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDisconnection, DeviceDiscoveryProvider, DeviceObservedState,
    DeviceRestoreEntry, DeviceRestoring, DeviceTransport, PhysicalDeviceConnection,
};
use trail_ios_device_contracts::*;
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, NormalizedPoint, SessionClientKind,
    SessionComponentFailure, SessionLifecycleState, SessionOwnerRequest, SessionReadiness, SessionSetupFailure,
    SessionTeardownReport,
};
use trail_session::{
    RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter, SessionHandle,
};
use trail_tools::{ScreenReaderCommand, ScreenReaderCursorTarget, ScreenReaderToolProvider, ToolSessionContext};

use super::{FakeIosDeviceState, Script};
use crate::IosDeviceToolsProvider;

struct Connection(FakeIosDeviceState);

impl Capabilities for Connection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn IosDeviceStateToolsConnection>(|| Arc::new(self.0.clone()));
        request.offer::<dyn DeviceRestoring>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for Connection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl DeviceRestoring for Connection {
    async fn restore(&self, _: &DeviceRestoreEntry) -> TrailResult<()> {
        Ok(())
    }
}

struct Adapter {
    device: DeviceDescriptor,
    input_failure: IosDeviceInputFailure,
}

impl Capabilities for Adapter {}

#[async_trait]
impl DeviceDiscoveryProvider for Adapter {
    fn adapter_id(&self) -> String {
        "voice-over-ios-device".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for Adapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosDevice
    }

    async fn resolve_device(&self, target: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *target != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unknown device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _: &DeviceDescriptor,
        _: &GenerationToken,
        _: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        let script =
            Script { voice_over: Some(true), input_failure: Some(self.input_failure.clone()), ..Script::default() };
        Ok(Arc::new(Connection(FakeIosDeviceState::new(script))))
    }

    async fn recover_session_absence(&self, _: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

struct Harness {
    runtime: Arc<RuntimeCoordinator>,
    handle: SessionHandle,
    device_id: DeviceId,
}

impl Harness {
    async fn new(input_failure: IosDeviceInputFailure) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosDevice, "00008150-0099").unwrap();
        let mut init =
            DeviceDescriptorInit::new(device_id.clone(), "iPhone", "iOS 27.2", DeviceObservedState::Started, 1);
        init.boot_identity = Some("boot-voice-over".to_owned());
        init.session_readiness = SessionReadiness::Ready;
        init.physical_connection = Some(
            PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None)
                .unwrap(),
        );
        let adapter = Adapter { device: DeviceDescriptor::new(init).unwrap(), input_failure };
        let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new(
            "daemon-voice-over-test",
            vec![Arc::new(adapter)],
        ))
        .unwrap();
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Test,
            "voice-over-test",
            "voice-over.test",
            "correlation-voice-over-test",
            None,
        )
        .unwrap();
        let handle = runtime.open_session(&device_id, &owner).await.unwrap();
        Self { runtime, handle, device_id }
    }

    fn context(&self) -> ToolSessionContext {
        ToolSessionContext::new(self.handle.access())
    }

    fn state(&self) -> Option<SessionLifecycleState> {
        let snapshots = self.runtime.session_snapshots();
        snapshots.into_iter().find(|snapshot| snapshot.device_id == self.device_id).map(|snapshot| snapshot.state)
    }

    async fn finish(self) {
        self.handle.close();
        self.runtime.shutdown().await;
    }
}

fn provider() -> IosDeviceToolsProvider {
    IosDeviceToolsProvider::new(std::env::temp_dir().join("trail-ios-device-tools-test-crashes"))
}

#[tokio::test]
async fn input_failures_respect_containment() {
    let cases = [
        (IosDeviceInputFailure::TunnelLost("link gone".into()), TrailErrorCode::DeviceNotReady, true, false),
        (IosDeviceInputFailure::Timeout("ack timeout".into()), TrailErrorCode::ActionOutcomeUnknown, false, true),
        (IosDeviceInputFailure::Unavailable("hid dropped".into()), TrailErrorCode::CapabilityUnavailable, true, true),
        (IosDeviceInputFailure::Rejected("bad contact".into()), TrailErrorCode::InvalidArgument, false, true),
    ];
    for (failure, code, retryable, spares_session) in cases {
        let harness = Harness::new(failure).await;
        let result = provider().perform_screen_reader_command(ScreenReaderCommand::First, &harness.context()).await;
        let Err(error) = result else { panic!("expected a failure") };
        assert_eq!(error.code, code);
        assert_eq!(error.retryable, retryable);
        if spares_session {
            assert!(error.is_generation_intact());
            assert!(error.spares_session());
            assert_eq!(harness.state(), Some(SessionLifecycleState::Ready));
        } else {
            assert!(error.is_device_disconnection());
            assert!(!error.is_generation_intact());
            assert!(!error.spares_session());
            assert_ne!(harness.state(), Some(SessionLifecycleState::Ready));
        }
        harness.finish().await;
    }
}

#[tokio::test]
async fn a_point_move_spares_the_session_on_a_timeout_and_retires_it_on_a_lost_tunnel() {
    let target = ScreenReaderCursorTarget::Point(NormalizedPoint::new(0.5, 0.5).unwrap());

    let harness = Harness::new(IosDeviceInputFailure::Timeout("slow".into())).await;
    let result = provider().move_screen_reader_cursor(&target, &harness.context()).await;
    let Err(error) = result else { panic!("expected action_outcome_unknown") };
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(error.is_generation_intact());
    assert_eq!(harness.state(), Some(SessionLifecycleState::Ready));
    harness.finish().await;

    let harness = Harness::new(IosDeviceInputFailure::TunnelLost("cut".into())).await;
    let result = provider().move_screen_reader_cursor(&target, &harness.context()).await;
    let Err(error) = result else { panic!("expected device_not_ready") };
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.is_device_disconnection());
    assert_ne!(harness.state(), Some(SessionLifecycleState::Ready));
    harness.finish().await;
}
