//! The physical Android network Tool refuses as `physical_unsupported`.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Capabilities, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, InMemoryDeviceRestoreLedger};
use trail_network::{NetworkProxyConfiguration, NetworkProxyProbeRequest};
use trail_runtime::{DeviceSessionConnection, SessionReadiness, SessionTeardownReport};
use trail_tools::{NetworkToolProvider, ToolSessionContext};

use super::device_support::{DeviceFixture, open_session, phone_provider};
use super::support::FakeAdb;
use crate::NETWORK_UNSUPPORTED_MESSAGE;

fn expect_refusal(error: &TrailError) {
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.message, NETWORK_UNSUPPORTED_MESSAGE);
    assert_eq!(error.detail_value("reason"), Some("physical_unsupported"));
    assert_eq!(error.detail_value("capability"), Some("network"));
}

#[tokio::test]
async fn configure_refuses_before_any_adb_command() {
    let fixture = DeviceFixture::open().await;
    let request =
        NetworkProxyConfiguration::new(NetworkProxyConfiguration::DEFAULT_HOST, 8080, None, "t1", "com.example.app")
            .unwrap();

    let error = fixture.provider.configure_network_proxy(&request, &fixture.context()).await.unwrap_err();

    expect_refusal(&error);
    assert!(fixture.adb.commands().is_empty());
}

#[tokio::test]
async fn clear_refuses_before_any_adb_command() {
    let fixture = DeviceFixture::open().await;

    let error = fixture.provider.clear_network_proxy(&fixture.context()).await.unwrap_err();

    expect_refusal(&error);
    assert!(fixture.adb.commands().is_empty());
}

#[tokio::test]
async fn probe_refuses_before_any_adb_command() {
    let fixture = DeviceFixture::open().await;
    let request = NetworkProxyProbeRequest::new("t1", "com.example.app").unwrap();

    let error = fixture.provider.probe_network_proxy(&request, &fixture.context()).await.unwrap_err();

    expect_refusal(&error);
    assert!(fixture.adb.commands().is_empty());
}

struct ForeignConnection;

impl Capabilities for ForeignConnection {}

#[async_trait]
impl DeviceSessionConnection for ForeignConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[tokio::test]
async fn another_namespace_is_still_rejected() {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "ABC").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id, "iPhone", "iOS 27", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot".to_owned());
    init.session_readiness = SessionReadiness::Ready;
    let (_runtime, handle) = open_session(
        DeviceDescriptor::new(init).unwrap(),
        Arc::new(ForeignConnection),
        Arc::new(InMemoryDeviceRestoreLedger::new()),
    )
    .await;
    let provider = phone_provider(Some("/test/adb"), FakeAdb::new());
    let context = ToolSessionContext::new(handle.access());

    let error = provider.clear_network_proxy(&context).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_ne!(error.message, NETWORK_UNSUPPORTED_MESSAGE);
}
