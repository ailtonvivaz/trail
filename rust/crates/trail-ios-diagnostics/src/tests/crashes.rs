use std::path::Path;

use trail_ios_toolchain::HostProcessIdentity;

use crate::crashes::{StartedProcess, StartedProcesses};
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

/// Takes what started from `running`, a list of pid, start time and executable. Reading one that
/// has none fails the test.
fn take(processes: &mut StartedProcesses, running: &[(i32, u64, Option<&str>)]) -> Vec<StartedProcess> {
    let identities = running.iter().map(|&(pid, start_seconds, _)| HostProcessIdentity {
        pid,
        start_seconds,
        start_microseconds: 0,
    });
    processes.take_from(identities, |pid| {
        let (_, _, executable) = running.iter().find(|process| process.0 == pid).unwrap();
        Some(executable.expect("read again").to_owned())
    })
}

fn started(pid: i32, executable: &str) -> StartedProcess {
    StartedProcess { pid, executable_path: executable.to_owned() }
}

#[test]
fn each_process_is_read_once_until_its_pid_belongs_to_another() {
    let mut processes = StartedProcesses::default();

    let first = take(&mut processes, &[(10, 1, Some("/usr/libexec/backboardd")), (11, 1, Some("/apps/First"))]);
    let second = take(&mut processes, &[(10, 1, None), (11, 1, None), (12, 2, Some("/apps/Second"))]);
    let reused = take(&mut processes, &[(10, 1, None), (11, 3, Some("/apps/Third")), (12, 2, None)]);

    assert_eq!(first, [started(10, "/usr/libexec/backboardd"), started(11, "/apps/First")]);
    assert_eq!(second, [started(12, "/apps/Second")]);
    assert_eq!(reused, [started(11, "/apps/Third")]);
}

#[test]
fn a_process_still_being_launched_is_read_again() {
    let mut processes = StartedProcesses::default();

    for launcher in ["/runtime/usr/libexec/xpcproxy_sim", "/runtime/sbin/launchd_sim"] {
        assert_eq!(take(&mut processes, &[(10, 1, Some(launcher))]), []);
        assert!(processes.awaits_launch());
    }

    assert_eq!(take(&mut processes, &[(10, 1, Some("/apps/First"))]), [started(10, "/apps/First")]);
    assert!(!processes.awaits_launch());
}

#[test]
fn a_process_that_never_becomes_its_job_stops_being_awaited_but_not_looked_at() {
    let mut processes = StartedProcesses::default();
    let stuck = (10, 1, Some("/runtime/usr/libexec/xpcproxy_sim"));

    let awaited = (0..100).take_while(|_| {
        assert_eq!(take(&mut processes, &[stuck]), []);
        processes.awaits_launch()
    });
    assert_eq!(awaited.count(), 19);

    // Another process being launched is awaited on its own.
    take(&mut processes, &[stuck, (11, 2, Some("/runtime/usr/libexec/xpcproxy_sim"))]);
    assert!(processes.awaits_launch());
    assert_eq!(
        take(&mut processes, &[(10, 1, Some("/apps/Late")), (11, 2, Some("/apps/Second"))]),
        [started(10, "/apps/Late"), started(11, "/apps/Second")]
    );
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
