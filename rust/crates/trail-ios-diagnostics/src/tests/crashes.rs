use std::path::Path;

use crate::{IosDiagnosticReportsScanner, bundle_identifier};

const UDID: &str = "D5412577-3A1C-4C1A-9BD7-FCFBE3BA26FB";
const OTHER_UDID: &str = "00000000-0000-0000-0000-000000000000";

/// The fixtures split between the folder and `Retired/`, plus files that are not this device's
/// crashes.
fn folders(root: &Path) -> IosDiagnosticReportsScanner {
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Tests/Fixtures/CrashReports/ios-simulator");
    let retired = root.join("Retired");
    std::fs::create_dir(&retired).unwrap();
    for (index, kind) in
        ["swift-fatal", "objc-exception", "bad-access", "abort", "background-thread"].iter().enumerate()
    {
        let folder = if index % 2 == 0 { root } else { retired.as_path() };
        std::fs::copy(fixtures.join(format!("{kind}.ips")), folder.join(format!("{kind}.ips"))).unwrap();
    }
    let other = std::fs::read_to_string(fixtures.join("abort.ips")).unwrap().replace(UDID, OTHER_UDID);
    std::fs::write(root.join("other-device.ips"), other).unwrap();
    std::fs::write(root.join("broken.ips"), "garbage").unwrap();
    std::fs::write(root.join("notes.txt"), "{}").unwrap();
    IosDiagnosticReportsScanner::new(vec![root.to_path_buf(), retired])
}

#[test]
fn reads_both_folders_of_this_device_only_oldest_first() {
    let root = tempfile::tempdir().unwrap();
    let scanner = folders(root.path());
    assert_eq!(scanner.report_files().len(), 7);
    let reports = scanner.reports(UDID);
    assert_eq!(reports.len(), 5);
    assert!(reports.is_sorted_by_key(|report| report.occurred_at));
    assert_eq!(reports[0].system_report_id, "5B5352F5-4D41-4DF8-BCD8-4E573BD618C6");
    assert_eq!(scanner.reports(OTHER_UDID).len(), 1);
    assert!(scanner.reports("FFFFFFFF-0000-0000-0000-000000000000").is_empty());
}

#[test]
fn a_process_is_named_by_its_own_bundle() {
    let root = tempfile::tempdir().unwrap();
    let bundle = root.path().join("data/Containers/Bundle/Application/1A2B/Sample.app");
    std::fs::create_dir_all(&bundle).unwrap();
    let mut info = plist::Dictionary::new();
    info.insert("CFBundleIdentifier".to_owned(), "com.example.sample.nativeios".into());
    plist::Value::Dictionary(info).to_file_binary(bundle.join("Info.plist")).unwrap();

    let executable = bundle.join("Sample");
    assert_eq!(bundle_identifier(executable.to_str().unwrap()).as_deref(), Some("com.example.sample.nativeios"));
    assert_eq!(bundle_identifier(root.path().join("Other.app/Other").to_str().unwrap()), None);
    assert_eq!(bundle_identifier("/usr/libexec/no-bundle"), None);
}
