//! `trail permissions`.

#[macro_use]
mod support;

use std::collections::BTreeMap;
use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    AppPermission, AppPermissionsResult, DeviceDescriptor, DeviceEnvironment, DeviceList, DeviceObservedState,
    DevicePlatform, PermissionChangeImpact, PermissionKind, PermissionStatus, ResponseMetadata, SessionReadiness,
    TrailProtocolVersion,
};

const DEVICE: &str = "ios-simulator:PERMISSIONS";
const APPLICATION: &str = "com.example.Permissions";

struct Fake {
    harness: Harness,
    camera: Mutex<PermissionStatus>,
}

impl Fake {
    fn new() -> Self {
        Self {
            harness: Harness::new().with_variable("TRAIL_DEVICE", DEVICE),
            camera: Mutex::new(PermissionStatus::Granted),
        }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "corr-permissions".to_owned() }
}

fn permission(kind: PermissionKind, status: PermissionStatus, identifier: &str) -> AppPermission {
    let settable = [PermissionStatus::NotDetermined, PermissionStatus::Denied, PermissionStatus::Granted];
    AppPermission::new(
        kind,
        status,
        settable.to_vec(),
        vec![identifier.to_owned()],
        settable.iter().map(|status| (*status, PermissionChangeImpact::None)).collect::<BTreeMap<_, _>>(),
        None,
    )
}

fn result(bundle_id: &str, camera: PermissionStatus) -> AppPermissionsResult {
    AppPermissionsResult {
        device_id: DEVICE.to_owned(),
        session_id: "session-permissions".to_owned(),
        generation: 1,
        bundle_id: bundle_id.to_owned(),
        permissions: vec![
            permission(PermissionKind::Camera, camera, "NSCameraUsageDescription"),
            permission(PermissionKind::Notifications, PermissionStatus::NotDetermined, "UNUserNotificationCenter"),
        ],
        note: None,
        metadata: metadata(),
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn devices(&self) -> TrailClientResult<DeviceList> {
        self.harness.record("devices");
        Ok(DeviceList {
            devices: vec![DeviceDescriptor {
                device_id: DEVICE.to_owned(),
                reference: DEVICE.to_owned(),
                platform: DevicePlatform::Ios,
                environment: DeviceEnvironment::Simulator,
                name: "Permissions Simulator".to_owned(),
                runtime: "iOS test".to_owned(),
                hardware_model: None,
                model_name: None,
                manufacturer: None,
                observed_state: DeviceObservedState::Started,
                boot_identity: Some("boot-permissions".to_owned()),
                session_readiness: SessionReadiness::Ready,
                diagnostic: None,
                screen_reader: None,
                physical_connection: None,
                observed_monotonic_nanoseconds: 1,
                holder: None,
                presence: None,
                is_known: false,
                last_seen_milliseconds: None,
                last_transport: None,
                display_state: None,
                usage: None,
            }],
            diagnostics: Vec::new(),
            not_configured: Vec::new(),
            configuration_required: false,
            metadata: metadata(),
        })
    }

    async fn list_app_permissions(&self, _device: &str, bundle_id: &str) -> TrailClientResult<AppPermissionsResult> {
        self.harness.record(format!("list:{bundle_id}"));
        Ok(result(bundle_id, *locked(&self.camera)))
    }

    async fn set_app_permission(
        &self,
        _device: &str,
        bundle_id: &str,
        kind: PermissionKind,
        status: trail_api::PermissionStatus,
    ) -> TrailClientResult<AppPermissionsResult> {
        let status = PermissionStatus::from(status);
        self.harness.record(format!("set:{bundle_id}:{}:{}", kind.as_str(), status.as_str()));
        *locked(&self.camera) = status;
        Ok(result(bundle_id, status))
    }

    async fn reset_app_permissions(&self, _device: &str, bundle_id: &str) -> TrailClientResult<AppPermissionsResult> {
        self.harness.record(format!("reset:{bundle_id}"));
        *locked(&self.camera) = PermissionStatus::NotDetermined;
        Ok(result(bundle_id, PermissionStatus::NotDetermined))
    }
}

#[tokio::test]
async fn permissions_list_set_and_reset_expose_the_complete_finite_surface() {
    let fake = Fake::new();
    let list = ["permissions", "list", "--app", APPLICATION];
    assert_eq!(run(&fake, &list).await, 0, "{}", fake.harness.errors());
    let set = ["permissions", "set", "--app", APPLICATION, "--kind", "camera", "--status", "denied"];
    assert_eq!(run(&fake, &set).await, 0, "{}", fake.harness.errors());
    let reset = ["permissions", "reset", "--app", APPLICATION, "--json"];
    assert_eq!(run(&fake, &reset).await, 0, "{}", fake.harness.errors());
    assert_eq!(
        fake.harness.calls(),
        [format!("list:{APPLICATION}"), format!("set:{APPLICATION}:camera:denied"), format!("reset:{APPLICATION}"),]
    );
    let output = fake.harness.output();
    for expected in ["camera\tgranted", "camera\tdenied", "\"command\":\"permissions reset\""] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
    let envelope: Value = serde_json::from_str(output.lines().last().unwrap()).unwrap();
    let impacts = envelope["data"]["permissions"][0]["impacts"].as_array().unwrap();
    assert!(
        impacts.iter().any(|impact| impact["status"] == json!("granted") && impact["impact"] == json!("none")),
        "{impacts:?}"
    );
}

#[tokio::test]
async fn unknown_kind_fails_before_device_discovery() {
    let fake = Fake::new();
    let arguments = ["permissions", "set", "--app", APPLICATION, "--kind", "made-up", "--status", "denied", "--json"];
    assert_ne!(run(&fake, &arguments).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    assert!(fake.harness.output().contains("invalid_argument"));
}
