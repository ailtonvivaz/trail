use trail_application::ApplicationExportDestination;

#[test]
fn an_export_creates_its_folder_and_never_overwrites() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("exports").join("app");
    let file = directory.join("base.apk");

    ApplicationExportDestination::prepare(&directory, std::slice::from_ref(&file)).unwrap();
    assert!(directory.is_dir());

    std::fs::write(&file, b"apk").unwrap();
    let error =
        ApplicationExportDestination::prepare(&directory, std::slice::from_ref(&file)).unwrap_err();
    assert_eq!(error.detail_value("field"), Some("destination"));
    assert_eq!(
        error.detail_value("path"),
        Some(file.display().to_string().as_str())
    );
}
