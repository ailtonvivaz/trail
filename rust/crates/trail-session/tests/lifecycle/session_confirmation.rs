use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Capabilities, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDiscoveryProvider};
use trail_runtime::{
    CleanupFailure, ConfirmableEffect, ConfirmationRequest, ConfirmationScope, DeviceSessionConnection,
    GenerationToken, SessionOperationKind, SessionOwnerRequest, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter};

use crate::lifecycle::helpers::{named_device, suffixed_owner};

fn uninstall() -> ConfirmationRequest {
    ConfirmationRequest::new(ConfirmableEffect::APPLICATION_UNINSTALL, "Uninstalls com.example.app from this device.")
}

fn restart() -> ConfirmationRequest {
    let mut request = ConfirmationRequest::new(ConfirmableEffect::DEVICE_RESTART, "Restarts this device.");
    request.scope = ConfirmationScope::EveryCall;
    request
}

#[test]
fn the_refusal_is_confirmation_required_with_the_effect_scope_and_summary() {
    let error = uninstall().required_error();
    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert!(!error.retryable);
    assert_eq!(error.detail_value("effect"), Some("application.uninstall"));
    assert_eq!(error.detail_value("scope"), Some("session"));
    assert_eq!(error.detail_value("summary"), Some(uninstall().summary.as_str()));
}

#[test]
fn effects_keep_their_wire_value_as_a_plain_string() {
    let data = serde_json::to_string(&ConfirmableEffect::LOCATION_SIMULATE).unwrap();
    assert_eq!(data, "\"location.simulate\"");
    assert_eq!(serde_json::from_str::<ConfirmableEffect>(&data).unwrap(), ConfirmableEffect::LOCATION_SIMULATE);
}

#[tokio::test]
async fn session_scope_asks_until_confirmed_then_holds_for_the_rest_of_the_session() {
    let fixture = ConfirmationFixture::new();
    let confirmed = fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("hold"), SessionOperationKind::Change, |access| async move {
            let refused = access.require_confirmation(&uninstall(), false).unwrap_err();
            assert_eq!(refused.code, TrailErrorCode::ConfirmationRequired);
            access.require_confirmation(&uninstall(), true)?;
            // Confirmed earlier in this Session: no flag needed now.
            access.require_confirmation(&uninstall(), false)?;
            Ok(access.confirmed_effects())
        })
        .await
        .unwrap();
    assert_eq!(confirmed, [ConfirmableEffect::APPLICATION_UNINSTALL].into());
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_yes_about_one_application_does_not_cover_another() {
    let fixture = ConfirmationFixture::new();
    fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("subject"), SessionOperationKind::Change, |access| async move {
            access.require_confirmation(&uninstall().about("com.example.app"), true)?;
            access.require_confirmation(&uninstall().about("com.example.app"), false)?;
            let refused = access.require_confirmation(&uninstall().about("com.example.other"), false).unwrap_err();
            assert_eq!(refused.code, TrailErrorCode::ConfirmationRequired);
            Ok(())
        })
        .await
        .unwrap();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn confirming_one_effect_does_not_confirm_another() {
    let fixture = ConfirmationFixture::new();
    fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &owner("independent"),
            SessionOperationKind::Change,
            |access| async move {
                access.require_confirmation(&uninstall(), true)?;
                let clipboard = ConfirmationRequest::new(ConfirmableEffect::CLIPBOARD_WRITE, "Writes the clipboard.");
                let refused = access.require_confirmation(&clipboard, false).unwrap_err();
                assert_eq!(refused.code, TrailErrorCode::ConfirmationRequired);
                Ok(())
            },
        )
        .await
        .unwrap();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_new_session_asks_again() {
    let fixture = ConfirmationFixture::new();
    fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("first"), SessionOperationKind::Change, |access| async move {
            access.require_confirmation(&uninstall(), true)
        })
        .await
        .unwrap();
    // The Session ends; the next one is a new generation.
    fixture.runtime.invalidate_session(
        &fixture.device.device_id,
        TrailError::new(TrailErrorCode::SessionStale, "Ended by the test."),
    );
    fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("second"), SessionOperationKind::Change, |access| async move {
            assert!(access.confirmed_effects().is_empty());
            let refused = access.require_confirmation(&uninstall(), false).unwrap_err();
            assert_eq!(refused.code, TrailErrorCode::ConfirmationRequired);
            Ok(())
        })
        .await
        .unwrap();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn every_call_scope_asks_every_time_and_remembers_nothing() {
    let fixture = ConfirmationFixture::new();
    fixture
        .runtime
        .with_session(
            &fixture.device.device_id,
            &owner("every-call"),
            SessionOperationKind::Change,
            |access| async move {
                access.require_confirmation(&restart(), true)?;
                let refused = access.require_confirmation(&restart(), false).unwrap_err();
                assert_eq!(refused.code, TrailErrorCode::ConfirmationRequired);
                assert!(access.confirmed_effects().is_empty());
                Ok(())
            },
        )
        .await
        .unwrap();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_session_without_any_confirmation_request_behaves_as_before() {
    let fixture = ConfirmationFixture::new();
    let effects = fixture
        .runtime
        .with_session(&fixture.device.device_id, &owner("plain"), SessionOperationKind::Change, |access| async move {
            access.ping().await?;
            Ok(access.confirmed_effects())
        })
        .await
        .unwrap();
    assert!(effects.is_empty());
    fixture.runtime.shutdown().await;
}

fn owner(suffix: &str) -> SessionOwnerRequest {
    suffixed_owner("confirmation", "session.confirmation", suffix)
}

struct ConfirmationFixture {
    device: DeviceDescriptor,
    runtime: Arc<RuntimeCoordinator>,
}

impl ConfirmationFixture {
    fn new() -> Self {
        let device = named_device(DeviceNamespace::AndroidEmulator, "confirmation", "Confirmation Device", "Fake");
        let adapter = Arc::new(ConfirmationAdapter { device: device.clone() });
        let configuration = RuntimeCoordinatorConfiguration::new("daemon-confirmation", vec![adapter]);
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        Self { device, runtime }
    }
}

struct ConfirmationConnection;

impl Capabilities for ConfirmationConnection {}

#[async_trait]
impl DeviceSessionConnection for ConfirmationConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

struct ConfirmationAdapter {
    device: DeviceDescriptor,
}

impl Capabilities for ConfirmationAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for ConfirmationAdapter {
    fn adapter_id(&self) -> String {
        "confirmation-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for ConfirmationAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if *device_id != self.device.device_id {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "Unexpected confirmation device."));
        }
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(Arc::new(ConfirmationConnection))
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}
