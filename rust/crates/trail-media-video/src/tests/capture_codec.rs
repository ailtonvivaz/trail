use std::path::Path;
use std::sync::Arc;

use trail_base::TrailErrorCode;
use trail_daemon_services::{
    DaemonCaptureDevice, DaemonCaptureExportOptions, DaemonCaptureMedia, DaemonCapturePreview, DaemonCaptureStore,
};

use crate::HostCaptureCodec;

#[tokio::test]
async fn without_the_model_a_foldable_image_leaves_as_its_drawn_preview() {
    let fixture =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Tests/Fixtures/trailcapture/v1/image.trailcapture");
    let folder = tempfile::tempdir().unwrap();
    let mut manifest = DaemonCaptureStore::read(&fixture).unwrap();
    manifest.device = DaemonCaptureDevice {
        id: None,
        platform: "ios".to_owned(),
        kind: "simulator".to_owned(),
        name: Some("iPhone Duo".to_owned()),
        os: Some("iOS 27.2".to_owned()),
        foldable: true,
        hardware_model: None,
    };
    manifest.frame = None;
    manifest.preview = Some(DaemonCapturePreview {
        file: "QuickLook/Preview.png".to_owned(),
        thumbnail: None,
        look: "fold3D".to_owned(),
        quick_look: None,
        revision: None,
    });
    let media = DaemonCaptureMedia::new(Arc::new(HostCaptureCodec::default()));
    let options = DaemonCaptureExportOptions::default();

    let image = folder.path().join("image.png");
    let export = media.export(&manifest, &fixture, &options, None, &image, Arc::new(|_| {})).await.unwrap();
    assert!(export.width > 0);
    assert!(image.exists());

    manifest.preview = None;
    let error = media
        .export(&manifest, &fixture, &options, None, &folder.path().join("none.png"), Arc::new(|_| {}))
        .await
        .unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.details.iter().any(|detail| detail.key == "reason" && detail.value == "fold_model_missing"));
}
