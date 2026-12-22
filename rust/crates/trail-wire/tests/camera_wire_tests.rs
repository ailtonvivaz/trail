//! A Camera change that waits for a cold boot, as the wire carries it.

use trail_api::ProtocolVersion;
use trail_base::{DeviceId, DeviceNamespace};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_tools::{
    CameraMutationOperation, CameraMutationResult, CameraRuntimeSnapshot, CameraRuntimeState, CameraSource,
    CameraSourceFit, CameraSourceKind, CameraTransactionDisposition, CameraTransactionReport,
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
