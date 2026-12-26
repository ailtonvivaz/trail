//! The diagnostics archive of a development build and of a release build, from a machine a test
//! plants in a temporary folder.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use serde_json::{Value, json};
use tempfile::TempDir;
use trail_base::ContinuousRuntimeClock;
use trail_client_models::{
    DaemonHealth, DaemonStatus, DeviceList, HostReadinessReport, RunningDaemon, TrailClientError, TrailClientErrorCode,
    TrailProtocolVersion,
};
use trail_support_export::{
    CommandOutcome, DiagnosticsCommands, DiagnosticsDaemon, DiagnosticsEnvironment, DiagnosticsExport,
    DiagnosticsExporter, DiagnosticsSectionStatus as Status, write_zip_archive,
};

/// The name of the user's project, planted wherever the exporter reads.
const PROJECT: &str = "AcmeBank";

/// Runs `body` as a development build (`true`) or a release build does.
fn run_as<T>(reveals: bool, body: impl Future<Output = T>) -> T {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    trail_logging::with_reveals(reveals, || runtime.block_on(body))
}

/// What a host tool prints for a command line, or the command line itself.
struct Commands {
    answers: BTreeMap<String, String>,
}

#[async_trait]
impl DiagnosticsCommands for Commands {
    async fn run(&self, executable: &str, arguments: &[&str], _: Duration) -> CommandOutcome {
        let command = format!("{executable} {}", arguments.join(" ")).trim_end().to_owned();
        let text = self.answers.get(&command).cloned().unwrap_or_else(|| format!("{command}\n"));
        CommandOutcome::succeeded(text)
    }

    async fn run_to_file(&self, executable: &str, arguments: &[&str], _: Duration, file: &Path) -> CommandOutcome {
        match fs::write(file, format!("{executable} {}\n", arguments.join(" "))) {
            // As `log show` does when it is cut short: what it printed stays.
            Ok(()) => CommandOutcome::failed("did not finish in 45 seconds; kept what it printed"),
            Err(_) => CommandOutcome::failed("could not write"),
        }
    }
}

struct Daemon {
    status: DaemonStatus,
    health: Option<DaemonHealth>,
    readiness: Option<HostReadinessReport>,
    devices: Option<DeviceList>,
    calls: AtomicUsize,
}

impl Daemon {
    fn new(status: DaemonStatus) -> Self {
        Self { status, health: None, readiness: None, devices: None, calls: AtomicUsize::new(0) }
    }
}

#[async_trait]
impl DiagnosticsDaemon for Daemon {
    async fn status(&self) -> DaemonStatus {
        self.status.clone()
    }

    async fn health(&self) -> Result<Option<DaemonHealth>, TrailClientError> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Ok(self.health.clone())
    }

    async fn host_readiness(&self) -> Result<Option<HostReadinessReport>, TrailClientError> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Ok(self.readiness.clone())
    }

    async fn devices(&self) -> Result<Option<DeviceList>, TrailClientError> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Ok(self.devices.clone())
    }
}

struct Fixture {
    _root: TempDir,
    data: PathBuf,
    home: PathBuf,
    system: PathBuf,
    output: PathBuf,
    temporary: PathBuf,
}

/// 2026-11-20T12:34:56Z.
fn now() -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(1_795_178_096)
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let folder = |name: &str| {
            let folder = root.path().join(name);
            fs::create_dir_all(&folder).unwrap();
            folder
        };
        let (data, home, system) = (folder("data"), folder("home"), folder("system"));
        let (output, temporary) = (folder("out"), folder("tmp"));
        Self { _root: root, data, home, system, output, temporary }
    }

    fn write(&self, file: &Path, contents: impl AsRef<[u8]>) {
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, contents).unwrap();
    }

    fn write_log(&self, name: &str, contents: impl AsRef<[u8]>) {
        self.write(&self.data.join("logs").join(name), contents);
    }

    fn reports(&self) -> PathBuf {
        self.home.join("Library/Logs/DiagnosticReports")
    }

    fn exporter(&self, daemon: Arc<Daemon>) -> DiagnosticsExporter {
        let product = BTreeMap::from([("process".to_owned(), "tests".to_owned())]);
        self.exporter_with(daemon, product, BTreeMap::new())
    }

    fn exporter_with(
        &self,
        daemon: Arc<Daemon>,
        product: BTreeMap<String, String>,
        answers: BTreeMap<String, String>,
    ) -> DiagnosticsExporter {
        DiagnosticsExporter::new(DiagnosticsEnvironment {
            data_directory: self.data.clone(),
            home_directory: self.home.clone(),
            system_root: self.system.clone(),
            temporary_directory: self.temporary.clone(),
            now: Arc::new(now),
            product,
            clock: ContinuousRuntimeClock::shared(),
            commands: Arc::new(Commands { answers }),
            daemon,
            archive: write_zip_archive,
        })
    }

    /// Every file of the archive, by its path inside it, after a `/`.
    fn unzip(&self, archive: &str) -> BTreeMap<String, String> {
        let mut zip = zip::ZipArchive::new(fs::File::open(archive).unwrap()).unwrap();
        let mut files = BTreeMap::new();
        for index in 0..zip.len() {
            let mut entry = zip.by_index(index).unwrap();
            if entry.is_dir() {
                continue;
            }
            let mut bytes = Vec::new();
            entry.read_to_end(&mut bytes).unwrap();
            let name = entry.name().unwrap().into_owned();
            files.insert(format!("/{name}"), String::from_utf8(bytes).unwrap_or_default());
        }
        files
    }
}

fn find<'a>(files: &'a BTreeMap<String, String>, suffix: &str) -> Option<&'a str> {
    files.iter().find(|(path, _)| path.ends_with(suffix)).map(|(_, text)| text.as_str())
}

fn statuses(export: &DiagnosticsExport) -> BTreeMap<&str, Status> {
    export.sections.iter().map(|section| (section.name.as_str(), section.status)).collect()
}

#[test]
fn with_the_daemon_stopped_the_archive_is_still_complete_and_says_what_it_left_out() {
    let fixture = Fixture::new();
    fixture.write_log(
        "daemon.log",
        "2026-11-20T12:00:00.000Z debug   daemon[1] daemon.bootstrap: step\n\
         2026-11-20T12:00:01.000Z error   daemon[1] runtime.session: Session failed\n\
         \tdetail on the next line\n\
         2026-11-20T12:00:02.000Z notice  daemon[1] daemon.bootstrap: Daemon stopped\n",
    );
    let daemon = Arc::new(Daemon::new(DaemonStatus::Stopped {}));
    let exporter = fixture.exporter(daemon.clone());

    let export = run_as(true, exporter.export(Some(&fixture.output), None)).unwrap();

    assert!(export.path.ends_with(".zip"));
    assert!(Path::new(&export.path).exists());
    let status = statuses(&export);
    assert_eq!(status.get("logs"), Some(&Status::Collected));
    assert_eq!(status.get("errors"), Some(&Status::Collected));
    assert_eq!(status.get("host"), Some(&Status::Collected));
    let unified_log = if cfg!(target_os = "macos") { Status::Collected } else { Status::Skipped };
    assert_eq!(status.get("oslog"), Some(&unified_log), "A cut-short unified log keeps what it printed.");
    assert_eq!(status.get("daemon-status"), Some(&Status::Collected));
    assert_eq!(status.get("doctor"), Some(&Status::Skipped));
    assert_eq!(status.get("devices"), Some(&Status::Skipped));
    assert_eq!(daemon.calls.load(Ordering::SeqCst), 0, "The export must never reach a daemon it did not find running.");

    let files = fixture.unzip(&export.path);
    assert!(files.keys().any(|path| path.ends_with("/manifest.json")));
    assert!(files.keys().any(|path| path.ends_with("/logs/daemon.log")));
    assert_eq!(
        find(&files, "/errors.txt"),
        Some("2026-11-20T12:00:01.000Z error   daemon[1] runtime.session: Session failed\n\tdetail on the next line\n")
    );
    let manifest = find(&files, "/manifest.json").unwrap();
    assert!(manifest.contains("\"subsystem\" : \"app.vivaz.trail\""));
    assert!(manifest.contains("the export does not start it"));
}

#[test]
fn a_log_that_is_not_utf8_still_gives_its_errors_and_the_quick_look_crashes_travel() {
    let fixture = Fixture::new();
    let mut bytes = b"2026-11-20T12:00:01.000Z error   daemon[1] daemon.transport: Listener failed\n".to_vec();
    bytes.extend_from_slice(&[0xE2, 0x82]);
    bytes.push(b'\n');
    fixture.write_log("daemon.log", bytes);
    fixture.write(&fixture.reports().join("TrailQuickLookThumbnail-2026-11-20-120000.ips"), "{}");
    fixture.write(&fixture.reports().join("Safari-2026-11-20-120000.ips"), "{}");
    let exporter = fixture.exporter(Arc::new(Daemon::new(DaemonStatus::Stopped {})));

    let export = run_as(true, exporter.export(Some(&fixture.output), None)).unwrap();

    let files = fixture.unzip(&export.path);
    assert!(find(&files, "/errors.txt").is_some_and(|errors| errors.contains("Listener failed")));
    assert!(files.keys().any(|path| path.ends_with("/crashes/TrailQuickLookThumbnail-2026-11-20-120000.ips")));
    assert!(!files.keys().any(|path| path.contains("Safari")));
}

#[test]
fn the_daemons_token_and_device_credentials_never_travel() {
    let fixture = Fixture::new();
    let token = format!("token-{}", uuid::Uuid::new_v4());
    fixture.write(&fixture.data.join("runtime/credentials/token"), &token);
    fixture
        .write(&fixture.data.join("runtime/registry-v1.json"), r#"{"pid":42,"tokenRelativePath":"credentials/token"}"#);
    fixture.write_log("cli.log", "2026-11-20T12:00:00.000Z notice  cli[2] cli: Command started\n");
    let exporter = fixture.exporter(Arc::new(Daemon::new(DaemonStatus::Stopped {})));

    let export = run_as(true, exporter.export(Some(&fixture.output), None)).unwrap();

    let files = fixture.unzip(&export.path);
    assert!(files.keys().any(|path| path.ends_with("/trail/registry.json")));
    assert!(!files.values().any(|text| text.contains(&token)));
    assert!(!files.keys().any(|path| path.contains("credentials")));
}

#[test]
fn with_the_daemon_running_it_asks_for_health_doctor_and_devices() {
    let fixture = Fixture::new();
    let daemon = Arc::new(Daemon::new(running("boot", "http://127.0.0.1:1")));
    let exporter = fixture.exporter(daemon.clone());

    let export = run_as(true, exporter.export(Some(&fixture.output), None)).unwrap();

    assert_eq!(daemon.calls.load(Ordering::SeqCst), 3);
    // The fake answers nothing, as a daemon that stopped between the status and the call does.
    let status = statuses(&export);
    assert_eq!(status.get("daemon-health"), Some(&Status::Skipped));
    assert_eq!(status.get("doctor"), Some(&Status::Skipped));
}

#[test]
fn a_destination_folder_gets_a_dated_name_and_anything_else_must_be_a_new_zip_in_an_existing_folder() {
    let fixture = Fixture::new();
    let exporter = fixture.exporter(Arc::new(Daemon::new(DaemonStatus::Stopped {})));
    let export_to = |destination: PathBuf| run_as(true, exporter.export(Some(&destination), None));

    let in_folder = export_to(fixture.output.clone()).unwrap();
    assert_eq!(
        Path::new(&in_folder.path).file_name().and_then(|name| name.to_str()),
        Some("trail-diagnostics-20261120T123456Z.zip")
    );

    let named = fixture.output.join("for-support.zip");
    let export = export_to(named.clone()).unwrap();
    assert_eq!(PathBuf::from(export.path), trail_host::paths::standardized(&named));

    let refused = |destination: PathBuf| export_to(destination).unwrap_err().code;
    assert_eq!(refused(fixture.output.join("notes.txt")), TrailClientErrorCode::InvalidArgument);
    assert_eq!(refused(fixture.output.join("missing/x.zip")), TrailClientErrorCode::InvalidArgument);
    fs::write(&named, b"").unwrap();
    assert_eq!(refused(named), TrailClientErrorCode::InvalidArgument, "An existing file is never replaced.");
}

fn write_plist(file: &Path, entries: &[(&str, &str)]) {
    fs::create_dir_all(file.parent().unwrap()).unwrap();
    let dictionary: plist::Dictionary =
        entries.iter().map(|(key, value)| ((*key).to_owned(), plist::Value::String((*value).to_owned()))).collect();
    plist::Value::Dictionary(dictionary).to_file_xml(file).unwrap();
}

#[test]
fn the_host_summary_reads_the_toolchain_files_that_decide_what_trail_can_do() {
    let fixture = Fixture::new();
    let simulator = fixture.system.join("Library/Developer/PrivateFrameworks/CoreSimulator.framework");
    write_plist(
        &simulator.join("Versions/A/Resources/Info.plist"),
        &[
            ("CFBundleShortVersionString", "1051.17"),
            ("CFBundleVersion", "1051.17.7"),
            ("DTPlatformVersion", "27.2"),
            ("DTXcode", "2720"),
            ("DTXcodeBuild", "27C50"),
        ],
    );
    fixture.write(&simulator.join("Resources/Platforms/iphoneos/usr/libexec/dtuhidd"), "");
    let exporter = fixture.exporter(Arc::new(Daemon::new(DaemonStatus::Stopped {})));

    let export = run_as(true, exporter.export(Some(&fixture.output), None)).unwrap();

    let files = fixture.unzip(&export.path);
    if !cfg!(target_os = "macos") {
        assert!(find(&files, "/host/summary.txt").is_none(), "The summary is about Apple's toolchain.");
        if cfg!(windows) {
            assert!(find(&files, "/host/windows-version.txt").unwrap().starts_with("Windows "));
            assert!(find(&files, "/host/uname.txt").is_none(), "No tool of another system is asked for.");
        } else {
            assert!(find(&files, "/host/os-release.txt").is_some());
        }
        return;
    }
    let lines: Vec<&str> = find(&files, "/host/summary.txt").unwrap().lines().collect();
    assert!(
        lines.contains(&"CoreSimulator: 1051.17 (1051.17.7) DTXcode=2720 DTXcodeBuild=27C50 DTPlatformVersion=27.2")
    );
    assert!(lines.contains(&"CoreDevice: absent"));
    assert!(lines.contains(&"guest dtuhidd: present"));
    assert!(lines.contains(&"guest dtpasteboardd: absent"));
    assert!(lines.contains(&"DeviceKit: absent"));
}

fn running(boot: &str, base_url: &str) -> DaemonStatus {
    DaemonStatus::Running {
        daemon: RunningDaemon {
            daemon_boot_id: boot.to_owned(),
            process_id: 42,
            base_url: base_url.to_owned(),
            protocol_version: TrailProtocolVersion { major: 0, minor: 1 },
            product_version: None,
            executable: None,
        },
    }
}

fn user_home() -> String {
    std::env::var("HOME").unwrap_or_default()
}

fn user_name() -> String {
    std::env::var("USER").unwrap_or_default()
}

/// A release build's machine, with the user's project in every file and tool output the exporter
/// reads.
struct Release {
    fixture: Fixture,
    simulator_id: String,
    image_uuid: String,
}

impl Release {
    fn new() -> Self {
        let release = Self {
            fixture: Fixture::new(),
            simulator_id: uuid::Uuid::new_v4().to_string().to_uppercase(),
            image_uuid: uuid::Uuid::new_v4().to_string().to_uppercase(),
        };
        release.plant_project();
        release
    }

    fn plant_project(&self) {
        let fixture = &self.fixture;
        let (user, home, lowercased) = (user_name(), user_home(), PROJECT.to_lowercase());
        fixture.write_log(
            "daemon.dev.log",
            format!(
                "2026-11-20T12:00:00.000Z error   daemon[1] ios.app: Launch failed bundle=com.{lowercased}.app \
                 path={home}/{PROJECT}/App.app user={user}\n"
            ),
        );
        fixture
            .write_log("daemon.dev.log.1", format!("2026-11-20T11:00:00.000Z debug   daemon[1] ios.app: {PROJECT}\n"));
        fixture.write_log(
            "daemon.log",
            "2026-11-20T12:00:01.000Z error   daemon[2] daemon.transport: Listener failed bundle=<hash:0011aabb>\n\
             2026-11-20T12:00:02.000Z notice  daemon[2] daemon.bootstrap: Daemon started\n",
        );

        let registry = json!({
            "schemaVersion": 1,
            "pid": 42,
            "protocolVersion": { "major": 0, "minor": 1 },
            "processStartIdentity": PROJECT,
            "daemonBootId": uuid::Uuid::new_v4().to_string(),
            "baseUrl": format!("http://{PROJECT}.local:4242"),
            "canonicalHost": format!("{PROJECT}.local"),
            "tokenRelativePath": format!("credentials/{PROJECT}"),
            "createdAt": "2026-11-20T12:00:00Z",
            "readyAt": "2026-11-20T12:00:01Z",
            "buildIdentity": format!("{PROJECT}-build"),
            "project": format!("{home}/{PROJECT}"),
        });
        fixture.write(&fixture.data.join("runtime/registry-v1.json"), registry.to_string());

        // A renamed Xcode: its version travels, its file name does not.
        write_plist(
            &fixture.system.join(format!("Applications/Xcode-{PROJECT}.app/Contents/Info.plist")),
            &[("CFBundleShortVersionString", "27.2"), ("DTXcode", "2720"), ("DTXcodeBuild", "27C50")],
        );

        let header = json!({
            "app_name": "traild",
            "bug_type": "309",
            "name": "traild",
            "procPath": format!("{home}/{PROJECT}/traild"),
        });
        let mut asi = serde_json::Map::new();
        asi.insert(PROJECT.to_owned(), json!([format!("{PROJECT} said no")]));
        let body = json!({
            "procPath": format!("{home}/{PROJECT}/traild"),
            "asi": asi,
            "exception": { "type": "EXC_CRASH", "signal": "SIGABRT" },
            "faultingThread": 0,
            "threads": [{
                "triggered": true,
                "name": format!("{PROJECT} worker"),
                "queue": format!("com.{PROJECT}.queue"),
                "frames": [
                    { "imageOffset": 1234, "imageIndex": 0, "symbol": format!("{PROJECT}.login()") },
                    { "imageOffset": 99, "imageIndex": 1, "symbol": "abort" },
                ],
            }],
            "usedImages": [
                { "uuid": self.image_uuid, "path": format!("{home}/{PROJECT}/traild"), "name": "traild" },
                {
                    "uuid": uuid::Uuid::new_v4().to_string(),
                    "path": "/usr/lib/system/libsystem_c.dylib",
                    "name": "libsystem_c.dylib",
                },
            ],
        });
        let reports = fixture.reports();
        fixture.write(&reports.join("traild-2026-11-20-120000.ips"), format!("{header}\n{body}"));
        fixture.write(&reports.join("traild-2026-11-20-110000.ips"), format!("not a report {PROJECT}"));
        fixture.write(&reports.join("trail-2026-11-20-100000.crash"), format!("Process: {PROJECT}"));
    }

    fn exporter(&self, status: DaemonStatus) -> DiagnosticsExporter {
        let home = user_home();
        let metadata = json!({
            "protocolVersion": { "major": 0, "minor": 1 },
            "correlationId": format!("{PROJECT}-request"),
        });
        let leak = json!({
            "code": format!("{PROJECT}_code"),
            "message": format!("{PROJECT} failed at {home}/{PROJECT}"),
            "fields": [{ "key": "bundle", "value": format!("com.{PROJECT}.app") }],
        });
        let runtime_id = "com.apple.CoreSimulator.SimRuntime.iOS-26-2";
        let product = [
            ("process", "trail".to_owned()),
            ("client", "cli".to_owned()),
            ("build", format!("{PROJECT}-build")),
            ("executable", format!("{home}/{PROJECT}/trail")),
            ("traild", format!("{home}/{PROJECT}/traild")),
            ("os", format!("Version 27.2 ({PROJECT})")),
            ("version", "1.0".to_owned()),
        ];
        let product = product.into_iter().map(|(key, value)| (key.to_owned(), value)).collect();
        let runtimes = json!({ "runtimes": [{
            "platform": "iOS",
            "version": "26.2",
            "buildversion": "23C54",
            "isAvailable": true,
            "identifier": runtime_id,
            "name": "iOS 26.2",
            "bundlePath": format!("{home}/{PROJECT}/iOS.simruntime"),
        }] });
        let mut by_runtime = serde_json::Map::new();
        by_runtime.insert(
            runtime_id.to_owned(),
            json!([{
                "udid": self.simulator_id,
                "state": "Booted",
                "name": format!("{PROJECT} QA iPhone"),
                "dataPath": format!("{home}/Library/Developer/CoreSimulator/Devices/{}/data", self.simulator_id),
                "logPath": format!("{home}/Library/Logs/{PROJECT}"),
                "deviceTypeIdentifier": format!("com.{PROJECT}.phone"),
            }]),
        );
        let answers = [
            ("/usr/bin/xcode-select -p", format!("{home}/{PROJECT}/Xcode.app/Contents/Developer\n")),
            (
                "/usr/sbin/pkgutil --pkg-info com.apple.pkg.XcodeSystemResources",
                format!(
                    "package-id: com.apple.pkg.XcodeSystemResources\nversion: 27.0.0.0.1\nvolume: /\n\
                     location: {PROJECT}\n"
                ),
            ),
            ("/usr/bin/xcrun simctl list runtimes -j", runtimes.to_string()),
            ("/usr/bin/xcrun simctl list devices available -j", json!({ "devices": by_runtime }).to_string()),
        ];
        let answers = answers.into_iter().map(|(command, text)| (command.to_owned(), text)).collect();

        let mut daemon = Daemon::new(status);
        daemon.health = Some(
            serde_json::from_value(json!({
                "daemonBootId": format!("{PROJECT}-boot"),
                "adapters": [{ "adapterId": format!("{PROJECT}-adapter"), "status": "degraded", "diagnostic": leak }],
                "metadata": metadata,
            }))
            .unwrap(),
        );
        daemon.readiness = Some(
            serde_json::from_value(json!({
                "canUseTrail": true,
                "configurationRequired": false,
                "probes": [{
                    "adapterId": "ios-simulator",
                    "platform": "ios",
                    "status": "ready",
                    "availableDeviceCount": 1,
                    "diagnostic": leak,
                    "toolchain": {
                        "selection": PROJECT,
                        "path": format!("{home}/{PROJECT}/Xcode.app"),
                        "version": "27.2",
                        "build": format!("{PROJECT} build"),
                        "payloadSkew": { "installedVersion": PROJECT, "repairCommand": format!("sudo {PROJECT}") },
                    },
                }],
                "pollExceptions": [],
                "metadata": metadata,
            }))
            .unwrap(),
        );
        daemon.devices = Some(
            serde_json::from_value(json!({
                "devices": [
                    {
                        "deviceId": format!("ios-simulator:{}", self.simulator_id),
                        "reference": PROJECT,
                        "platform": "ios",
                        "environment": "simulator",
                        "name": format!("{PROJECT} QA iPhone"),
                        "runtime": format!("{PROJECT} OS"),
                        "hardwareModel": PROJECT,
                        "observedState": "started",
                        "bootIdentity": uuid::Uuid::new_v4().to_string(),
                        "sessionReadiness": "ready",
                        "diagnostic": { "code": "device_not_ready", "message": PROJECT, "fields": [] },
                        "observedMonotonicNanoseconds": 7,
                        "known": true,
                    },
                    {
                        "deviceId": format!("android-emulator:Pixel_{PROJECT}"),
                        "reference": "emulator-5554",
                        "platform": "android",
                        "environment": "emulator",
                        "name": format!("Pixel {PROJECT}"),
                        "runtime": format!("Android {PROJECT}"),
                        "observedState": "stopped",
                        "sessionReadiness": "notProbed",
                        "observedMonotonicNanoseconds": 8,
                        "known": true,
                    },
                ],
                "diagnostics": [leak],
                "notConfigured": [{ "adapterId": PROJECT, "platform": "android", "reason": "android_sdk_not_found" }],
                "configurationRequired": false,
                "metadata": metadata,
            }))
            .unwrap(),
        );
        self.fixture.exporter_with(Arc::new(daemon), product, answers)
    }

    fn running() -> DaemonStatus {
        running(&uuid::Uuid::new_v4().to_string(), "http://127.0.0.1:4242")
    }
}

/// No file but the user's own note names the project, the user or their home folder.
fn expect_only_trail(files: &BTreeMap<String, String>) {
    let forbidden = [PROJECT.to_lowercase(), user_name().to_lowercase(), user_home().to_lowercase()];
    assert!(!files.is_empty());
    for (path, text) in files.iter().filter(|(path, _)| !path.ends_with("/description.txt")) {
        let lowered = text.to_lowercase();
        for word in forbidden.iter().filter(|word| !word.is_empty()) {
            assert!(!lowered.contains(word.as_str()), "{path} carries {word}");
        }
        assert!(!path.to_lowercase().contains(&PROJECT.to_lowercase()), "{path} is named after the project");
    }
}

fn names_under<'a>(files: &'a BTreeMap<String, String>, folder: &str) -> Vec<&'a str> {
    files.keys().filter(|path| path.contains(folder)).filter_map(|path| path.rsplit('/').next()).collect()
}

#[test]
fn nothing_of_the_users_project_travels_wherever_the_exporter_reads_it() {
    let release = Release::new();
    let fixture = &release.fixture;
    let exporter = release.exporter(Release::running());
    let note = format!("{PROJECT} crashes on login");

    let export = run_as(false, exporter.export(Some(&fixture.output), Some(&note))).unwrap();
    let files = fixture.unzip(&export.path);

    expect_only_trail(&files);
    assert!(files.keys().any(|path| path.ends_with("/description.txt")), "The user's own note travels as written.");
    assert!(files.keys().any(|path| path.ends_with("/logs/daemon.log")));
    assert!(!files.keys().any(|path| path.contains(".dev.log")), "A revealing process's log never travels.");
    assert!(!files.keys().any(|path| path.ends_with("/oslog.txt")));
    assert_eq!(names_under(&files, "/host/"), ["facts.json"]);
    assert_eq!(names_under(&files, "/crashes/"), ["summary.json"]);
    assert!(find(&files, "/errors.txt").is_some_and(|errors| errors.contains("Listener failed")));
    let status = statuses(&export);
    assert_eq!(status.get("oslog"), Some(&Status::Skipped));
    assert_eq!(status.get("devices"), Some(&Status::Collected));
    assert_eq!(status.get("crashes"), Some(&Status::Collected));

    // A status whose reason is free text says only its state.
    let reason = format!("registry at /Users/dev/{PROJECT} unreadable");
    let exporter = release.exporter(DaemonStatus::Indeterminate { reason });
    let destination = fixture.output.join("indeterminate.zip");
    let indeterminate = run_as(false, exporter.export(Some(&destination), None)).unwrap();
    let second = fixture.unzip(&indeterminate.path);
    expect_only_trail(&second);
    assert!(find(&second, "/trail/daemon-status.json").is_some_and(|text| text.contains("\"indeterminate\"")));
}

#[test]
fn the_typed_files_say_what_support_needs() {
    let release = Release::new();
    let fixture = &release.fixture;
    let exporter = release.exporter(Release::running());

    let export = run_as(false, exporter.export(Some(&fixture.output), None)).unwrap();
    let files = fixture.unzip(&export.path);
    let parsed = |suffix: &str| -> Value { serde_json::from_str(find(&files, suffix).unwrap()).unwrap() };

    let list = parsed("/trail/devices.json");
    let devices = list["devices"].as_array().unwrap();
    assert_eq!(devices[0]["deviceId"], json!(format!("ios-simulator:{}", release.simulator_id)));
    assert_eq!(devices[0]["observedState"], json!("started"));
    assert!(devices[1]["deviceId"].as_str().is_some_and(|id| id.starts_with("android-emulator:<hash:")));
    assert!(devices.iter().all(|device| {
        device.get("name").is_none() && device.get("reference").is_none() && device.get("runtime").is_none()
    }));
    assert_eq!(devices[0]["diagnostic"]["code"], json!("device_not_ready"));

    let host = parsed("/host/facts.json");
    let simulator = &host["simulators"][0];
    assert_eq!(simulator["udid"], json!(release.simulator_id));
    assert_eq!(simulator["state"], json!("Booted"));
    assert_eq!(simulator["platform"], json!("iOS"));
    assert_eq!(simulator["runtimeVersion"], json!("26.2"));
    assert_eq!(host["xcodeSystemResources"], json!("27.0.0.0.1"));
    assert_eq!(host["selectedXcode"]["location"], json!("elsewhere"));
    assert_eq!(host["toolchain"]["xcodesInApplications"][0]["version"], json!("27.2"));

    let crashes = parsed("/crashes/summary.json");
    let report = &crashes["reports"][0];
    assert_eq!(report["process"], json!("traild"));
    assert_eq!(report["exceptionType"], json!("EXC_CRASH"));
    assert_eq!(report["signal"], json!("SIGABRT"));
    assert_eq!(report["frames"][0]["offset"], json!(1234));
    let images = report["images"].as_array().unwrap();
    assert_eq!(images.first().unwrap()["uuid"], json!(release.image_uuid));
    assert_eq!(images.first().unwrap()["kind"], json!("traild"));
    assert_eq!(images.last().unwrap()["kind"], json!("system"));
    assert_eq!(crashes["unparsed"], json!(1));
    assert_eq!(crashes["otherFormats"], json!(1));

    let registry = parsed("/trail/registry.json");
    assert_eq!(registry["pid"], json!(42));
    assert_eq!(registry["createdAt"], json!(1_795_176_000));
    let keys: BTreeSet<&str> = registry.as_object().unwrap().keys().map(String::as_str).collect();
    let expected = ["schemaVersion", "pid", "protocolVersion", "daemonBootId", "buildIdentity", "createdAt", "readyAt"];
    assert_eq!(keys, BTreeSet::from(expected));

    let manifest = parsed("/manifest.json");
    assert_eq!(manifest["subsystem"], json!(trail_logging::SUBSYSTEM));
    let sections = manifest["sections"].as_array().unwrap();
    assert!(sections.iter().any(|section| section["name"] == "oslog" && section["status"] == "skipped"));
    assert!(sections.iter().any(|section| section["name"] == "devices" && section["status"] == "collected"));
    assert!(
        sections.iter().all(|section| {
            section.as_object().unwrap().keys().map(String::as_str).collect::<BTreeSet<_>>()
                == BTreeSet::from(["name", "status"])
        }),
        "A release section carries no free text."
    );
    assert_eq!(manifest["product"]["client"], json!("cli"));
}
