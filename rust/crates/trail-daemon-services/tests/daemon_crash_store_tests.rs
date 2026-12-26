use std::collections::HashSet;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use tempfile::TempDir;
use trail_base::{DeviceId, DeviceNamespace};
use trail_daemon_services::{DaemonCrashFilter, DaemonCrashStore};
use trail_diagnostics::{
    CrashAttachment, CrashCompleteness, CrashDiscovery, CrashKind, CrashPendingReason, CrashProcessRole, CrashReport,
    CrashSource, CrashSourceKind,
};

const SAMPLE: &str = "com.example.app";
const ANDROID_SAMPLE: &str = "com.example.app.android";

fn iphone() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "00008150-001A2B3C4D5E6F70").unwrap()
}

fn pixel() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_8_API_36").unwrap()
}

fn t0() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_800_000_000)
}

fn at(seconds: u64) -> SystemTime {
    t0() + Duration::from_secs(seconds)
}

fn crash_of(
    offset: u64,
    device: DeviceId,
    app: Option<&str>,
    role: CrashProcessRole,
    system_report_id: Option<&str>,
) -> CrashReport {
    let date = at(offset);
    let completeness =
        if system_report_id.is_none() { CrashCompleteness::Provisional } else { CrashCompleteness::Complete };
    let mut report = CrashReport::new(
        DaemonCrashStore::make_id(date),
        device,
        app.map(str::to_owned),
        app.unwrap_or("SpringBoard"),
        Some(42),
        role,
        CrashDiscovery::Live,
        CrashKind::SwiftFatal,
        completeness,
        date,
    );
    report.pending_reason = Some(CrashPendingReason::AwaitingSystemReport);
    report.message = Some("CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal".to_owned());
    report.system_report_id = system_report_id.map(str::to_owned);
    report.sources =
        vec![CrashSource::new(CrashSourceKind::ProcessExit, Some("pid 42".to_owned()), None, None, date, None)];
    report
}

fn crash(offset: u64) -> CrashReport {
    crash_of(offset, iphone(), Some(SAMPLE), CrashProcessRole::Application, None)
}

fn ids(reports: &[CrashReport]) -> Vec<&str> {
    reports.iter().map(|report| report.id.as_str()).collect()
}

fn listed(store: &DaemonCrashStore, filter: DaemonCrashFilter) -> Vec<String> {
    store.reports(&filter).into_iter().map(|report| report.id).collect()
}

fn all(store: &DaemonCrashStore) -> Vec<String> {
    listed(store, DaemonCrashFilter::default())
}

fn set(values: &[&str]) -> HashSet<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

#[test]
fn a_crash_written_reads_back_the_same() {
    let root = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path());
    let crash = crash(0);

    store.write(&crash).unwrap();

    assert_eq!(store.report(&crash.id).unwrap(), Some(crash));
}

#[test]
fn expiry_deletes_crashes_before_the_cutoff_without_growing_the_forgotten_list() {
    let root = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path());
    let retention = DaemonCrashStore::RETENTION.as_secs();
    let old = crash_of(0, iphone(), Some(SAMPLE), CrashProcessRole::Application, Some("OLD-IPS"));
    let recent = crash(retention);
    for crash in [&old, &recent] {
        store.write(crash).unwrap();
    }

    let expired = store.expire(at(retention - 1)).unwrap();

    assert_eq!(ids(&expired), [old.id.as_str()]);
    assert_eq!(all(&store), std::slice::from_ref(&recent.id));
    assert!(store.forgotten_system_report_ids(&iphone()).is_empty());
}

#[test]
fn listing_is_newest_first_filtered_and_shows_system_processes_only_when_asked() {
    let root = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path());
    let old = crash(0);
    let new = crash(10);
    let android = crash_of(20, pixel(), Some(ANDROID_SAMPLE), CrashProcessRole::Application, None);
    let spring_board = crash_of(30, iphone(), None, CrashProcessRole::System, None);
    for crash in [&old, &new, &android, &spring_board] {
        store.write(crash).unwrap();
    }
    let filter = DaemonCrashFilter::default;

    assert_eq!(all(&store), [android.id.clone(), new.id.clone(), old.id.clone()]);
    let with_system = listed(&store, DaemonCrashFilter { include_system: true, ..filter() });
    assert_eq!(with_system.first(), Some(&spring_board.id));
    let of_iphone = listed(&store, DaemonCrashFilter { device_id: Some(iphone()), ..filter() });
    assert_eq!(of_iphone, [new.id.clone(), old.id.clone()]);
    let of_app = DaemonCrashFilter { application_id: Some(ANDROID_SAMPLE.to_owned()), ..filter() };
    assert_eq!(listed(&store, of_app), std::slice::from_ref(&android.id));
    let since = listed(&store, DaemonCrashFilter { since: Some(at(5)), ..filter() });
    assert_eq!(since, [android.id.clone(), new.id.clone()]);
    assert_eq!(listed(&store, DaemonCrashFilter { limit: Some(1), ..filter() }), std::slice::from_ref(&android.id));
}

#[test]
fn known_system_reports_per_device_include_second_reports_a_crash_absorbed() {
    let root = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path());
    let first = "data_app_native_crash@1:4890";
    let mut absorbing = crash_of(0, pixel(), Some(SAMPLE), CrashProcessRole::Application, Some(first));
    absorbing.sources.push(CrashSource::new(
        CrashSourceKind::Tombstone,
        None,
        None,
        None,
        t0(),
        Some("SYSTEM_TOMBSTONE@2:4890".to_owned()),
    ));
    store.write(&absorbing).unwrap();
    store.write(&crash_of(1, iphone(), Some(SAMPLE), CrashProcessRole::Application, Some("5B5352F5"))).unwrap();

    assert_eq!(store.known_system_report_ids(&pixel()), set(&[first, "SYSTEM_TOMBSTONE@2:4890"]));
    assert_eq!(store.known_system_report_ids(&iphone()), set(&["5B5352F5"]));
}

#[test]
fn raw_sources_are_copied_inside_the_crashs_folder_once() {
    let root = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path().join("crashes"));
    let crash = crash(0);
    store.write(&crash).unwrap();
    let original = root.path().join("Example App-2026-11-07-134538.ips");
    std::fs::write(&original, b"header\n{}").unwrap();
    let file = CrashAttachment::File(original);

    let kept = store.keep(&file, &crash.id).unwrap();

    assert_eq!(kept, "sources/Example App-2026-11-07-134538.ips");
    assert!(store.folder(&crash.id).join(&kept).exists());
    assert_eq!(store.keep(&file, &crash.id).unwrap(), kept);
    let contents = CrashAttachment::Contents { name: "dropbox-data_app_crash-1.txt".to_owned(), data: b"x".to_vec() };
    assert_eq!(store.keep(&contents, &crash.id).unwrap(), "sources/dropbox-data_app_crash-1.txt");
    assert_eq!(DaemonCrashStore::safe_name("../../etc/passwd"), "-..-etc-passwd");
}

#[test]
fn a_folder_that_does_not_decode_is_skipped_and_a_forged_id_is_refused() {
    let root = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path());
    let good = crash(0);
    store.write(&good).unwrap();
    let broken = root.path().join(DaemonCrashStore::make_id(at(1)));
    std::fs::create_dir_all(&broken).unwrap();
    std::fs::write(broken.join(DaemonCrashStore::REPORT_FILENAME), b"{not json").unwrap();
    std::fs::create_dir_all(root.path().join("not-an-id")).unwrap();

    assert_eq!(all(&store), std::slice::from_ref(&good.id));
    assert_eq!(store.report("../x").unwrap(), None);
    assert!(store.delete(&["../x".to_owned()]).is_err());
}

#[test]
fn delete_by_id_and_clear_by_filter_and_a_unique_prefix_resolves() {
    let root = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path());
    let a = crash(0);
    let b = crash(100_000);
    let c = crash_of(0, pixel(), Some(ANDROID_SAMPLE), CrashProcessRole::Application, None);
    for crash in [&a, &b, &c] {
        store.write(crash).unwrap();
    }

    assert_eq!(store.resolve(&b.id.to_lowercase()).unwrap(), b.id);
    assert!(store.resolve("ZZZZ").is_err());

    store.delete(std::slice::from_ref(&a.id)).unwrap();
    assert_eq!(store.report(&a.id).unwrap(), None);
    let of_pixel = DaemonCrashFilter { device_id: Some(pixel()), ..Default::default() };
    let cleared = store.delete_matching(&of_pixel).unwrap();
    assert_eq!(ids(&cleared), [c.id.as_str()]);
    assert_eq!(all(&store), std::slice::from_ref(&b.id));
    assert!(store.resolve("").is_err());
}

#[test]
fn a_deleted_crashs_system_reports_stay_known_so_history_never_brings_it_back() {
    let root = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path());
    let crash = crash_of(0, iphone(), Some(SAMPLE), CrashProcessRole::Application, Some("INCIDENT-1"));
    store.write(&crash).unwrap();

    store.delete(std::slice::from_ref(&crash.id)).unwrap();

    assert!(all(&store).is_empty());
    assert_eq!(store.known_system_report_ids(&iphone()), set(&["INCIDENT-1"]));
    assert!(store.known_system_report_ids(&pixel()).is_empty());
    // Survives a restart: a new store over the same folder reads the list back.
    assert_eq!(DaemonCrashStore::new(root.path()).known_system_report_ids(&iphone()), set(&["INCIDENT-1"]));
    store.forget(&set(&["LATE-2"]), &iphone()).unwrap();
    assert_eq!(store.known_system_report_ids(&iphone()), set(&["INCIDENT-1", "LATE-2"]));
}

#[test]
fn export_copies_the_report_and_the_kept_sources_into_a_new_folder_named_after_the_crash() {
    let root = TempDir::new().unwrap();
    let out = TempDir::new().unwrap();
    let store = DaemonCrashStore::new(root.path());
    let crash = crash(0);
    store.write(&crash).unwrap();
    let raw = CrashAttachment::Contents { name: "system-report.ips".to_owned(), data: b"raw".to_vec() };
    store.keep(&raw, &crash.id).unwrap();
    let directory = out.path().to_str().unwrap();

    let first = store.export(&crash.id, directory).unwrap();
    assert_eq!(first.folder, out.path().join(&crash.id));
    assert_eq!(first.files, ["crash.json", "sources/system-report.ips"]);
    let second = store.export(&crash.id, directory).unwrap();
    assert_eq!(second.folder, out.path().join(format!("{}-2", crash.id)));
    assert!(store.export(&crash.id, "relative/path").is_err());
    assert!(store.export(&crash.id, out.path().join("missing").to_str().unwrap()).is_err());
}
