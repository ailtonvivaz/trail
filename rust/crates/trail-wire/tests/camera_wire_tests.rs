//! A Camera change that waits for a cold boot, as the wire carries it.

use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_tools::{
    CameraMutationOperation, CameraMutationResult, CameraRuntimeSnapshot, CameraRuntimeState, CameraSource,
    CameraSourceFit, CameraSourceKind, CameraTransactionDisposition, CameraTransactionReport,
    HostCameraAuthorizationState, HostCameraCatalog, HostCameraDevice, HostCameraKind,
};

#[test]
fn a_pending_change_keeps_the_flag_the_cold_boot_needs() {
    let mut current = CameraRuntimeSnapshot::new(CameraRuntimeState::Pending);
    current.pending_source = Some(
        CameraSource::new(CameraSourceKind::Webcam, None, Some("webcam1".to_owned()), CameraSourceFit::Contain, None)
            .unwrap(),
    );
    current.diagnostic = Some(SafeDiagnostic::new(
        "android_camera_cold_boot_required",
        "Camera source requires a caller-approved cold boot.",
        vec![DiagnosticField { key: "requiredFlag".to_owned(), value: "-camera-back webcam1".to_owned() }],
    ));
    let mutation = CameraMutationResult {
        device_id: DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_9_API_36").unwrap(),
        session_id: "session-camera-android".to_owned(),
        generation: 5,
        report: CameraTransactionReport {
            operation: CameraMutationOperation::SetSource,
            disposition: CameraTransactionDisposition::Committed,
            previous: CameraRuntimeSnapshot::new(CameraRuntimeState::Off),
            current,
            failure: None,
            rollback_failure: None,
        },
    };

    let response = trail_wire::camera_mutation(&mutation, "corr-camera-pending", ProtocolVersion::CURRENT).unwrap();
    let wire = serde_json::to_value(&response).unwrap();

    assert_eq!(wire["report"]["current"]["state"], "pending");
    assert_eq!(wire["report"]["current"]["diagnostic"]["fields"][0]["key"], "requiredFlag");
    assert_eq!(wire["report"]["current"]["diagnostic"]["fields"][0]["value"], "-camera-back webcam1");
    assert_eq!(wire["metadata"]["protocolVersion"]["major"], ProtocolVersion::CURRENT.major);
    assert_eq!(wire["metadata"]["protocolVersion"]["minor"], ProtocolVersion::CURRENT.minor);
}

#[test]
fn the_cameras_of_the_mac_use_the_words_of_the_contract() {
    let device = DeviceId::new(DeviceNamespace::IosSimulator, "00008150-001A2B3C4D5E6F70").unwrap();
    let devices = HostCameraKind::ALL
        .iter()
        .map(|kind| HostCameraDevice::new(kind.as_str(), "Camera", *kind, true, None, None, Vec::new()).unwrap())
        .collect::<Vec<_>>();
    let mut authorizations = Vec::new();
    let mut kinds = serde_json::Value::Null;
    for authorization in HostCameraAuthorizationState::ALL {
        let catalog = HostCameraCatalog::new(*authorization, devices.clone(), Vec::new()).unwrap();
        let response =
            trail_wire::host_camera_catalog(&device, "session", 1, &catalog, "corr", ProtocolVersion::CURRENT).unwrap();
        let wire = serde_json::to_value(&response).unwrap();
        authorizations.push(wire["catalog"]["authorization"].clone());
        kinds = wire["catalog"]["devices"].as_array().unwrap().iter().map(|device| device["kind"].clone()).collect();
    }

    assert_eq!(authorizations, ["authorized", "denied", "restricted", "not-determined", "not-applicable"]);
    assert_eq!(kinds, serde_json::json!(["built-in", "external", "continuity", "desk-view", "virtual", "unknown"]));
}
