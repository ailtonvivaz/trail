use std::sync::Arc;

use async_trait::async_trait;
use futures_util::FutureExt as _;
use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::IosSimulatorConfiguration;
use trail_tools::{HostCameraAuthorizationState, HostCameraKind};

use super::*;
use crate::camera_host_catalog::CameraHostDeviceKind;
use crate::test_support::{Session, StatefulExecutor};

struct Stub(TrailResult<IosHostCameraCatalogSnapshot>);

#[async_trait]
impl IosHostCameraCatalogListing for Stub {
    async fn snapshot(&self) -> TrailResult<IosHostCameraCatalogSnapshot> {
        self.0.clone()
    }
}

struct Fixture {
    _data: tempfile::TempDir,
    tool: IosSimulatorCameraTool,
    session: Session,
}

async fn fixture() -> Fixture {
    let data = tempfile::tempdir().unwrap();
    let configuration = IosSimulatorConfiguration::new(data.path());
    let hooks = IosSimulatorHooksCoordinator::new(configuration.clone(), Arc::new(StatefulExecutor::default()))
        .dylib_resolver(Arc::new(|| async { Ok(None) }.boxed()));
    let tool = IosSimulatorCameraTool::new(configuration, hooks);
    let session = Session::open(DeviceNamespace::IosSimulator, "HOST-CAMERA-TEST").await;
    Fixture { _data: data, tool, session }
}

fn device(id: &str, name: &str, kind: CameraHostDeviceKind) -> CameraHostDevice {
    CameraHostDevice { id: id.to_owned(), name: name.to_owned(), kind }
}

#[tokio::test]
async fn maps_the_host_catalog_keeping_virtual_cameras() {
    let fixture = fixture().await;
    let catalog = Stub(Ok(IosHostCameraCatalogSnapshot {
        authorization: CameraHostAuthorization::Authorized,
        devices: vec![
            device("builtin-id", "Built-in Camera", CameraHostDeviceKind::BuiltIn),
            device("desk-id", "Desk View", CameraHostDeviceKind::DeskView),
            device("virtual-id", "Virtual Camera", CameraHostDeviceKind::Virtual),
        ],
        default_device_id: Some("builtin-id".to_owned()),
    }));

    let listed = fixture.tool.list_host_cameras_from(&fixture.session.context(), &catalog).await.unwrap();

    assert_eq!(listed.authorization, HostCameraAuthorizationState::Authorized);
    let devices = &listed.devices;
    assert_eq!(devices.iter().map(|d| d.id.as_str()).collect::<Vec<_>>(), ["builtin-id", "desk-id", "virtual-id"]);
    assert_eq!(
        devices.iter().map(|d| d.kind).collect::<Vec<_>>(),
        [HostCameraKind::BuiltIn, HostCameraKind::DeskView, HostCameraKind::Virtual]
    );
    assert!(devices.iter().all(|d| d.supported && d.diagnostics.is_empty()));
    assert_eq!(devices.iter().map(|d| d.selected).collect::<Vec<_>>(), [Some(false); 3]);
    assert_eq!(devices.iter().map(|d| d.is_default).collect::<Vec<_>>(), [Some(true), Some(false), Some(false)]);
    assert!(listed.diagnostics.is_empty());
}

#[tokio::test]
async fn reports_the_host_grant_even_without_devices() {
    let fixture = fixture().await;
    for (authorization, expected, code) in [
        (CameraHostAuthorization::Denied, HostCameraAuthorizationState::Denied, "ios_camera_host_authorization_denied"),
        (
            CameraHostAuthorization::Restricted,
            HostCameraAuthorizationState::Restricted,
            "ios_camera_host_authorization_restricted",
        ),
        (
            CameraHostAuthorization::NotDetermined,
            HostCameraAuthorizationState::NotDetermined,
            "ios_camera_host_authorization_not_determined",
        ),
    ] {
        let catalog =
            Stub(Ok(IosHostCameraCatalogSnapshot { authorization, devices: Vec::new(), default_device_id: None }));

        let listed = fixture.tool.list_host_cameras_from(&fixture.session.context(), &catalog).await.unwrap();

        assert_eq!(listed.authorization, expected);
        assert!(listed.devices.is_empty());
        assert_eq!(listed.diagnostics.iter().map(|d| d.code.as_str()).collect::<Vec<_>>(), [code]);
    }
}

#[tokio::test]
async fn keeps_a_host_catalog_failure() {
    let fixture = fixture().await;
    let expected = TrailError::new(TrailErrorCode::HostTransportUnavailable, "Host Camera discovery failed.")
        .detail("operation", "host-cameras");

    let error = fixture
        .tool
        .list_host_cameras_from(&fixture.session.context(), &Stub(Err(expected.clone())))
        .await
        .unwrap_err();

    assert_eq!(error, expected);
}
