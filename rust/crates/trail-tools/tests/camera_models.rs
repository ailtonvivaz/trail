//! Camera values: validation and wire forms.

use crate::support;

use support::text;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_tools::*;

use CameraSourceKind as Kind;

fn source(kind: Kind, path: Option<&str>, webcam: Option<&str>) -> TrailResult<CameraSource> {
    CameraSource::new(kind, path.map(str::to_owned), webcam.map(str::to_owned), CameraSourceFit::Contain, None)
}

#[test]
fn a_selection_round_trips_with_its_canonical_keys() {
    let image =
        CameraSource::new(Kind::Image, text("/tmp/trail-camera.png"), None, CameraSourceFit::Cover, None).unwrap();
    let selection = CameraSourceSelection::new(image.clone(), "com.example.CameraApp").unwrap();
    let object = serde_json::to_value(&selection).unwrap();
    assert_eq!(object["applicationId"], "com.example.CameraApp");
    assert!(object.get("applicationID").is_none());
    assert_eq!(object["source"]["path"], "/tmp/trail-camera.png");
    assert!(object["source"].get("webcamId").is_none());
    let decoded: CameraSourceSelection = serde_json::from_value(object).unwrap();
    assert_eq!(decoded, selection);
}

#[test]
fn generated_sources_constrain_the_picture_and_keep_qr_text_on_the_selection() {
    let select = |kind| CameraSourceSelection::new(source(kind, None, None).unwrap(), "com.example.app").unwrap();
    let qr = "é".repeat(128);
    let selection = select(Kind::Blue).with_qr(Some(qr.clone())).unwrap();
    let object = serde_json::to_value(&selection).unwrap();
    assert_eq!(object["qr"], qr);
    assert!(object["source"].get("qr").is_none());
    assert_eq!(serde_json::from_value::<CameraSourceSelection>(object).unwrap(), selection);
    for invalid in ["", "a\0b", &"é".repeat(129)] {
        let error = select(Kind::Red).with_qr(Some(invalid.into())).unwrap_err();
        assert_eq!(error.detail_value("field"), Some("qr"));
    }
    assert!(select(Kind::Pattern).with_qr(Some(qr)).is_err());
    for kind in [Kind::Pattern, Kind::Blue, Kind::Red] {
        assert!(source(kind, Some("/tmp/test.png"), None).is_err());
        assert!(source(kind, None, Some("camera-1")).is_err());
        assert!(CameraSource::new(kind, None, None, CameraSourceFit::Cover, None).is_err());
        assert!(CameraSource::new(kind, None, None, CameraSourceFit::Contain, Some(true)).is_err());
    }
}

#[test]
fn invalid_sources_and_applications_are_rejected() {
    let long = "p".repeat(camera_tool_limits::MAXIMUM_PATH_BYTES + 1);
    let cases: [(TrailResult<()>, &str); 7] = [
        (source(Kind::Image, None, None).map(drop), "path"),
        (source(Kind::Image, Some("/tmp/image.png"), Some("camera-1")).map(drop), "webcamId"),
        (source(Kind::Video, Some(" /tmp/video.mov"), None).map(drop), "path"),
        (source(Kind::Webcam, Some("/tmp/image.png"), None).map(drop), "path"),
        (source(Kind::Webcam, None, Some("")).map(drop), "webcamId"),
        (source(Kind::Image, Some(&long), None).map(drop), "path"),
        (
            CameraSourceSelection::new(source(Kind::Webcam, None, None).unwrap(), " com.example.CameraApp").map(drop),
            "applicationId",
        ),
    ];
    for (result, field) in cases {
        let error: TrailError = result.expect_err(field);
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        assert_eq!(error.detail_value("field"), Some(field));
    }
}

#[test]
fn there_is_no_cold_boot_unless_a_provider_says_so() {
    let description =
        CameraCapabilityDescription::new(Kind::ALL.to_vec(), CameraRuntimeSnapshot::new(CameraRuntimeState::Off));
    assert!(description.requires_cold_boot.is_empty());
    assert_eq!(description.cold_boot_policy, CameraColdBootPolicy::Unsupported);
    assert_eq!(description.applies_on, CameraApplyTiming::Immediate);
}

#[test]
fn a_caller_approved_cold_boot_is_described_without_running_it() {
    let description = CameraCapabilityDescription {
        requires_cold_boot: vec![Kind::Video, Kind::Webcam],
        cold_boot_policy: CameraColdBootPolicy::UserApprovalRequired,
        cold_boot_hint: text("-camera-back imagefile:/tmp/trail/source.png"),
        applies_on: CameraApplyTiming::NextCameraOpen,
        preview_origin: Some(CameraPreviewOrigin::InjectedSource),
        frame: Some(CameraFrameGeometry {
            width: 640,
            height: 480,
            safe_area: Some(CameraFrameRect { x: 0, y: 0, width: 360, height: 480 }),
            source: CameraFrameGeometrySource::PlatformDictated,
        }),
        ..CameraCapabilityDescription::new(Kind::ALL.to_vec(), CameraRuntimeSnapshot::new(CameraRuntimeState::Pending))
    };
    let encoded = serde_json::to_string(&description).unwrap();
    let decoded: CameraCapabilityDescription = serde_json::from_str(&encoded).unwrap();
    assert_eq!(decoded, description);
    assert!(decoded.cold_boot_hint.unwrap().starts_with("-camera-back imagefile:"));
    assert_eq!(decoded.preview_origin, Some(CameraPreviewOrigin::InjectedSource));
}

fn device(id: &str, diagnostics: Vec<SafeDiagnostic>) -> TrailResult<HostCameraDevice> {
    HostCameraDevice::new(id, "Host Camera", HostCameraKind::External, true, Some(true), None, diagnostics)
}

#[test]
fn a_host_catalog_keeps_identity_and_diagnostics() {
    let diagnostic = SafeDiagnostic::new(
        "camera_authorization_not_applicable",
        "Host Camera authorization is not applicable to this provider.",
        vec![DiagnosticField::new("providerId", "android-emulator-tools")],
    );
    let catalog = HostCameraCatalog::new(
        HostCameraAuthorizationState::NotApplicable,
        vec![device("webcam0", vec![diagnostic.clone()]).unwrap()],
        vec![diagnostic.clone()],
    )
    .unwrap();
    let encoded = serde_json::to_string(&catalog).unwrap();
    let decoded: HostCameraCatalog = serde_json::from_str(&encoded).unwrap();
    assert_eq!(decoded, catalog);
    assert_eq!(decoded.devices[0].id, "webcam0");
    assert_eq!(decoded.devices[0].selected, Some(true));
    assert_eq!(decoded.devices[0].is_default, None);
    assert_eq!(decoded.devices[0].diagnostics, [diagnostic]);
}

#[test]
fn a_host_catalog_rejects_unstable_and_duplicate_identifiers() {
    assert!(device(" webcam0", Vec::new()).is_err());
    let duplicate = device("stable-camera-id", Vec::new()).unwrap();
    assert!(
        HostCameraCatalog::new(
            HostCameraAuthorizationState::Authorized,
            vec![duplicate.clone(), duplicate],
            Vec::new(),
        )
        .is_err()
    );
}

#[test]
fn preview_and_code_contracts_are_bounded() {
    let png = CameraPreviewFormat::Png;
    assert!(CameraPreviewRequest::new(Some(0), png).is_err());
    let wide = camera_tool_limits::MAXIMUM_PREVIEW_WIDTH + 1;
    assert!(CameraPreviewRequest::new(Some(wide), png).is_err());
    let long = "x".repeat(camera_tool_limits::MAXIMUM_CODE_PAYLOAD_BYTES + 1);
    assert!(CameraFrameCode::new(long, CameraCodeSymbology::Qr).is_err());
    assert_eq!(CameraCodesPayload::new(None).unwrap().codes, None);
    assert_eq!(CameraCodesPayload::new(Some(Vec::new())).unwrap().codes, Some(Vec::new()));
}
