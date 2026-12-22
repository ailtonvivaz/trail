//! A tool operation reaches the provider of the device's platform.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_api::ProtocolVersion;
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_operations::{OperationBody, OperationReply, OperationRequest, OperationServices, OperationTable};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_network::{
    NetworkProxyConfiguration, NetworkProxyConfigurationPayload, NetworkProxyProbePayload, NetworkProxyProbeRequest,
};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter, FakeSessionStage};
use trail_tools::{
    AppPermissionsProviderPayload, CameraActivationConfirmationPayload, CameraCapabilityDescription,
    CameraCodesPayload, CameraMutationPayload, CameraPreviewPayload, CameraPreviewRequest, CameraRuntimeHealthPayload,
    CameraRuntimeSnapshot, CameraRuntimeState, CameraSourceSelection, CameraToolProvider, NetworkToolProvider,
    PermissionKind, PermissionStatus, PermissionsToolProvider, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityStatus, ToolOperationAvailability, ToolProvider, ToolSessionContext,
};

use crate::support::client;

struct CountingTools {
    namespace: DeviceNamespace,
    camera_descriptions: AtomicUsize,
    permission_lists: AtomicUsize,
}

impl Capabilities for CountingTools {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn CameraToolProvider>(|| self.clone());
        request.offer::<dyn PermissionsToolProvider>(|| self.clone());
        request.offer::<dyn NetworkToolProvider>(|| self.clone());
    }
}

#[async_trait]
impl ToolProvider for CountingTools {
    fn provider_id(&self) -> &str {
        "counting-tools"
    }

    fn namespace(&self) -> DeviceNamespace {
        self.namespace
    }

    async fn capabilities(&self, _context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        Ok([ToolCapabilityId::Network, ToolCapabilityId::Logs]
            .map(|id| {
                let operation = ToolOperationAvailability::new("read", ToolCapabilityStatus::Ready, None);
                ToolCapabilityAvailability::new(id, ToolCapabilityStatus::Ready, vec![operation], None)
            })
            .to_vec())
    }
}

#[async_trait]
impl NetworkToolProvider for CountingTools {
    async fn configure_network_proxy(
        &self,
        request: &NetworkProxyConfiguration,
        _: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyConfigurationPayload> {
        Ok(NetworkProxyConfigurationPayload {
            proxy: format!("{}:{}", request.host, request.port),
            mechanism: "test-hooks".to_owned(),
            ca_installed: false,
            requires_relaunch: true,
        })
    }

    async fn clear_network_proxy(&self, _: &ToolSessionContext) -> TrailResult<()> {
        Ok(())
    }

    async fn probe_network_proxy(
        &self,
        request: &NetworkProxyProbeRequest,
        _: &ToolSessionContext,
    ) -> TrailResult<NetworkProxyProbePayload> {
        Ok(NetworkProxyProbePayload {
            verified: true,
            traffic_id: Some(request.traffic_id.clone()),
            process_id: None,
            reason: None,
        })
    }
}

fn unused() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Not part of this test.")
}

#[async_trait]
impl CameraToolProvider for CountingTools {
    async fn describe_camera(&self, _: &ToolSessionContext) -> TrailResult<CameraCapabilityDescription> {
        self.camera_descriptions.fetch_add(1, Ordering::SeqCst);
        Ok(CameraCapabilityDescription::new(Vec::new(), CameraRuntimeSnapshot::new(CameraRuntimeState::Off)))
    }

    async fn set_camera_source(
        &self,
        _: &CameraSourceSelection,
        _: &ToolSessionContext,
    ) -> TrailResult<CameraMutationPayload> {
        Err(unused())
    }

    async fn clear_camera(&self, _: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Err(unused())
    }

    async fn camera_runtime_health(&self, _: &ToolSessionContext) -> TrailResult<CameraRuntimeHealthPayload> {
        Err(unused())
    }

    async fn restart_camera_runtime(&self, _: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Err(unused())
    }

    async fn release_camera_runtime(&self, _: &ToolSessionContext) -> TrailResult<CameraMutationPayload> {
        Err(unused())
    }

    async fn confirm_camera_active(&self, _: &ToolSessionContext) -> TrailResult<CameraActivationConfirmationPayload> {
        Err(unused())
    }

    async fn camera_preview(
        &self,
        _: &CameraPreviewRequest,
        _: &ToolSessionContext,
    ) -> TrailResult<CameraPreviewPayload> {
        Err(unused())
    }

    async fn read_camera_codes(&self, _: &ToolSessionContext) -> TrailResult<CameraCodesPayload> {
        Err(unused())
    }
}

#[async_trait]
impl PermissionsToolProvider for CountingTools {
    async fn list_permissions(
        &self,
        bundle_id: &str,
        _: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        self.permission_lists.fetch_add(1, Ordering::SeqCst);
        Ok(AppPermissionsProviderPayload::new(bundle_id, Vec::new(), None))
    }

    async fn set_permission(
        &self,
        _: &str,
        _: PermissionKind,
        _: PermissionStatus,
        _: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        Err(unused())
    }

    async fn reset_permissions(&self, _: &str, _: &ToolSessionContext) -> TrailResult<AppPermissionsProviderPayload> {
        Err(unused())
    }
}

#[tokio::test]
async fn camera_and_permissions_reach_the_provider_of_an_android_emulator_and_of_an_ios_simulator() {
    for namespace in [DeviceNamespace::AndroidEmulator, DeviceNamespace::IosSimulator] {
        let device_id = DeviceId::new(namespace, "tool-routes-device").unwrap();
        let mut device =
            DeviceDescriptorInit::new(device_id.clone(), "Device", "Fake", DeviceObservedState::Started, 1);
        device.boot_identity = Some("tool-routes-boot".to_owned());
        let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
            "fake-tool-routes",
            namespace,
            vec![DeviceDescriptor::new(device).unwrap()],
            None,
            None,
            None,
        ));
        let tools = Arc::new(CountingTools {
            namespace,
            camera_descriptions: AtomicUsize::new(0),
            permission_lists: AtomicUsize::new(0),
        });
        let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-tool-routes", vec![adapter]);
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        configuration.tool_providers = vec![tools.clone()];
        let runtime = DaemonRuntimeService::new(configuration).unwrap();
        let directory = tempfile::tempdir().unwrap();
        let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
            runtime,
            directory.path().join("data"),
            directory.path().join("cache"),
        ));
        let table = OperationTable::new(OperationServices { application, remote_access: None });

        for (operation, extra) in
            [("describeCamera", json!({})), ("listAppPermissions", json!({ "bundleId": "com.example.app" }))]
        {
            let mut body: Value = client(extra);
            body["deviceId"] = json!(device_id.to_string());
            let request = OperationRequest {
                path: HashMap::new(),
                query: HashMap::new(),
                body: body.to_string().into_bytes(),
                correlation_id: "corr-tool-routes".to_owned(),
                protocol_version: ProtocolVersion::CURRENT,
                client_name: None,
                through_remote: false,
            };
            let served = table.serve(operation, request).expect("the daemon serves this operation").await;
            assert!(served.is_ok(), "{operation} on {namespace:?}: {served:?}");
        }

        assert_eq!(tools.camera_descriptions.load(Ordering::SeqCst), 1, "{namespace:?}");
        assert_eq!(tools.permission_lists.load(Ordering::SeqCst), 1, "{namespace:?}");
    }
}

#[tokio::test]
async fn capability_discovery_and_finite_network_operations_share_one_session_and_release_it() {
    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "tool-release-device").unwrap();
    let mut device = DeviceDescriptorInit::new(device_id.clone(), "Device", "Fake", DeviceObservedState::Started, 1);
    device.boot_identity = Some("tool-release-boot".to_owned());
    let adapter = Arc::new(FakeSessionAdapter::new(vec![DeviceDescriptor::new(device).unwrap()]));
    let tools = Arc::new(CountingTools {
        namespace: DeviceNamespace::IosSimulator,
        camera_descriptions: AtomicUsize::new(0),
        permission_lists: AtomicUsize::new(0),
    });
    let mut configuration = DaemonRuntimeServiceConfiguration::new("daemon-tool-release", vec![adapter.clone()]);
    configuration.id_generator = Arc::new(FakeIdGenerator::new());
    configuration.tool_providers = vec![tools];
    let runtime = DaemonRuntimeService::new(configuration).unwrap();
    let directory = tempfile::tempdir().unwrap();
    let application = DaemonApplication::new(DaemonApplicationConfiguration::new(
        runtime,
        directory.path().join("data"),
        directory.path().join("cache"),
    ));
    let table = OperationTable::new(OperationServices { application: application.clone(), remote_access: None });
    let ask = async |operation: &str, extra: Value| {
        let mut body = client(extra);
        body["deviceId"] = json!(device_id.to_string());
        let request = OperationRequest {
            path: HashMap::new(),
            query: HashMap::new(),
            body: body.to_string().into_bytes(),
            correlation_id: "corr-tool-release".to_owned(),
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
            through_remote: false,
        };
        let reply = table.serve(operation, request).expect("the daemon serves this operation").await;
        match reply.unwrap() {
            OperationReply { status: 200, body: OperationBody::Json(body), .. } => body,
            other => panic!("expected a JSON body, got {other:?}"),
        }
    };

    let report = ask("listToolCapabilities", json!({})).await;
    assert_eq!(report["providerId"], "counting-tools");
    assert_eq!(report["deviceId"], device_id.to_string());
    let ids: Vec<_> =
        report["capabilities"].as_array().unwrap().iter().map(|entry| entry["capabilityId"].clone()).collect();
    assert_eq!(ids, [json!("logs"), json!("network")]);

    let proxy =
        json!({ "host": "127.0.0.1", "port": 8888, "trafficId": "capture-1", "applicationId": "com.example.app" });
    assert_eq!(ask("configureNetworkProxy", proxy).await["proxy"], "127.0.0.1:8888");
    let probed =
        ask("probeNetworkProxy", json!({ "trafficId": "capture-1", "applicationId": "com.example.app" })).await;
    assert_eq!(probed["verified"], true);
    assert_eq!(probed["trafficId"], "capture-1");
    assert_eq!(ask("clearNetworkProxy", json!({})).await["cleared"], true);

    let sessions = application.session_snapshots().unwrap();
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0].refcount, 0);
    assert!(sessions[0].owners.is_empty());
    assert_eq!(adapter.recorded_events().iter().filter(|event| event.stage == FakeSessionStage::Create).count(), 1);
    application.begin_shutdown().await;
}
