use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime};

use trail_android::command::*;
use trail_android::emulator::avd::*;
use trail_android::emulator::discovery::*;
use trail_android::emulator::endpoint::*;
use trail_android::emulator::profiles::*;
use trail_android::emulator::resolver::*;
use trail_android::emulator::silent::SilentEmulators;
use trail_android::tooling::*;
use trail_base::{DeviceEnvironment, DeviceId, DeviceNamespace, DevicePlatform, TrailError, TrailErrorCode};
use trail_device::{DeviceDescriptor, DeviceObservedState, SessionReadiness};

/// Answers by `executable arg arg…`; `None` and unknown commands cannot be run.
struct Script {
    responses: HashMap<String, Option<String>>,
    observed: Mutex<Vec<AndroidCommand>>,
}

impl Script {
    fn new(responses: &[(&str, Option<&str>)]) -> Self {
        Self {
            responses: responses.iter().map(|(key, value)| ((*key).to_owned(), value.map(str::to_owned))).collect(),
            observed: Mutex::default(),
        }
    }

    fn arguments(&self) -> Vec<String> {
        self.observed.lock().unwrap().iter().map(|command| command.arguments.join(" ")).collect()
    }
}

impl CommandRunner for Script {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        self.observed.lock().unwrap().push(command.clone());
        let key = format!("{} {}", command.executable.display(), command.arguments.join(" "));
        match self.responses.get(&key) {
            Some(Some(output)) => Ok(CommandResult {
                termination: CommandTermination::Exited(0),
                standard_output: output.clone(),
                standard_error: String::new(),
            }),
            _ => Err(CommandError::new(CommandErrorKind::SubprocessFailed, &command, None)),
        }
    }
}

fn tool(tool: HostTool) -> ResolvedHostTool {
    ResolvedHostTool {
        tool,
        executable_path: tool.name().into(),
        source: HostToolSource::ExplicitOverride,
        search_attempts: Vec::new(),
    }
}

async fn discover_in(
    directory: &Path,
    responses: &[(&str, Option<&str>)],
    running: &[&str],
    orphans: &[&str],
    now: u64,
) -> Result<Vec<DeviceDescriptor>, TrailError> {
    let running: HashSet<String> = running.iter().map(|name| (*name).to_owned()).collect();
    let orphans: HashSet<String> = orphans.iter().map(|name| (*name).to_owned()).collect();
    let tools = HostToolResolution { adb: tool(HostTool::Adb), emulator: tool(HostTool::Emulator) };
    EmulatorDiscovery::new(tools, Script::new(responses), directory.to_path_buf())
        .with_process_alive(move |name, _| running.contains(name))
        .with_installed_check(move |name, _| !orphans.contains(name))
        .discover(now)
        .await
}

async fn discover(responses: &[(&str, Option<&str>)], running: &[&str], now: u64) -> Vec<DeviceDescriptor> {
    discover_in(Path::new("/nonexistent/avd"), responses, running, &[], now).await.unwrap()
}

fn by_name<'a>(devices: &'a [DeviceDescriptor], name: &str) -> &'a DeviceDescriptor {
    devices.iter().find(|device| device.name == name).unwrap()
}

fn code(device: &DeviceDescriptor) -> Option<&str> {
    device.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str())
}

const BOOT_ID: &str = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
const BOOT_ID_UPPER: &str = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE\n";

#[test]
fn avd_and_adb_parsers_deduplicate_and_sort_deterministic_input() {
    assert_eq!(parse_avd_list("Pixel_Z\r\nINFO ignored\r\nPixel_A\r\nPixel_Z\r\n"), ["Pixel_A", "Pixel_Z"]);
    let devices = parse_adb_devices(
        "* daemon started successfully\nList of devices attached\nemulator-5556 offline transport_id:2\n\
         physical-device device product:phone\nemulator-5554 device product:sdk model:Pixel\n\
         emulator-5554 device product:sdk model:Pixel\n\n",
    )
    .unwrap();
    assert_eq!(
        devices,
        [
            AdbDeviceRecord { serial: "emulator-5554".into(), states: vec!["device".into()] },
            AdbDeviceRecord { serial: "emulator-5556".into(), states: vec!["offline".into()] },
        ]
    );
}

#[test]
fn malformed_adb_output_fails_instead_of_looking_like_an_empty_fleet() {
    assert!(parse_adb_devices("adb server protocol failure").is_err());
}

#[test]
fn device_ids_keep_the_unreserved_set_and_escape_everything_else() {
    let id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel 9 (é)~_.-").unwrap();
    assert_eq!(id.as_str(), "android-emulator:Pixel%209%20%28%C3%A9%29~_.-");
    let parsed = DeviceId::parse(id.as_str()).unwrap();
    assert_eq!((parsed.namespace(), parsed.native_identifier()), (DeviceNamespace::AndroidEmulator, "Pixel 9 (é)~_.-"));
    for invalid in ["android-emulator:a%2f", "android-emulator:a%41", "android-emulator:a b", "nope:a", "plain"] {
        assert_eq!(DeviceId::parse(invalid).unwrap_err().code, TrailErrorCode::InvalidArgument, "{invalid}");
    }
    assert!(DeviceId::new(DeviceNamespace::AndroidEmulator, "").is_err());
}

#[tokio::test]
async fn stopped_ready_transitioning_and_unavailable_avds_merge_deterministically() {
    let devices = discover(
        &[
            ("emulator -list-avds", Some("Pixel_Stopped\nPixel_Ready\n")),
            (
                "adb devices -l",
                Some(
                    "List of devices attached\nemulator-5558 offline transport_id:3\n\
                     emulator-5556 device transport_id:2\nemulator-5554 device transport_id:1",
                ),
            ),
            ("adb -s emulator-5554 emu avd name", Some("Pixel_Ready\nOK\n")),
            ("adb -s emulator-5554 shell getprop sys.boot_completed", Some("1\n")),
            ("adb -s emulator-5554 shell cat /proc/sys/kernel/random/boot_id", Some(BOOT_ID_UPPER)),
            ("adb -s emulator-5556 emu avd name", Some("Pixel_Booting\n")),
            ("adb -s emulator-5556 shell getprop sys.boot_completed", Some("0\n")),
            ("adb -s emulator-5558 emu avd name", Some("Pixel_Offline\n")),
        ],
        &[],
        42,
    )
    .await;

    let names: Vec<&str> = devices.iter().map(|device| device.name.as_str()).collect();
    assert_eq!(names, ["Pixel_Booting", "Pixel_Offline", "Pixel_Ready", "Pixel_Stopped"]);
    let stopped = by_name(&devices, "Pixel_Stopped");
    assert_eq!(stopped.observed_state, DeviceObservedState::Stopped);
    assert_eq!(stopped.session_readiness, SessionReadiness::NotProbed);
    let booting = by_name(&devices, "Pixel_Booting");
    assert_eq!(booting.observed_state, DeviceObservedState::Transitioning);
    assert_eq!(booting.session_readiness, SessionReadiness::Probing);
    let offline = by_name(&devices, "Pixel_Offline");
    assert_eq!(offline.observed_state, DeviceObservedState::Unavailable);
    assert_eq!(code(offline), Some("android_adb_device_unavailable"));

    let ready = by_name(&devices, "Pixel_Ready");
    assert_eq!(ready.device_id.as_str(), "android-emulator:Pixel_Ready");
    assert_eq!(ready.platform, DevicePlatform::Android);
    assert_eq!(ready.environment, DeviceEnvironment::Emulator);
    assert_eq!(ready.runtime, "Android");
    assert_eq!(ready.observed_state, DeviceObservedState::Started);
    assert_eq!(ready.session_readiness, SessionReadiness::Ready);
    assert_eq!(ready.boot_identity.as_deref(), Some(BOOT_ID));
    assert_eq!(ready.observed_monotonic_nanoseconds, 42);
}

#[tokio::test]
async fn an_avd_missing_from_adb_whose_emulator_runs_is_transitioning_not_stopped() {
    let devices = discover(
        &[
            ("emulator -list-avds", Some("Pixel_Rebooting\nPixel_Stopped\n")),
            // A reboot: adb sends an empty list between the old transport and the new one.
            ("adb devices -l", Some("List of devices attached\n")),
        ],
        &["Pixel_Rebooting"],
        1,
    )
    .await;
    let rebooting = by_name(&devices, "Pixel_Rebooting");
    assert_eq!(rebooting.observed_state, DeviceObservedState::Transitioning);
    assert_eq!(rebooting.session_readiness, SessionReadiness::Probing);
    assert_eq!(by_name(&devices, "Pixel_Stopped").observed_state, DeviceObservedState::Stopped);
}

#[tokio::test]
async fn an_offline_emulator_whose_process_runs_is_booting_with_the_adb_evidence() {
    let responses = [
        ("emulator -list-avds", Some("Pixel_Booting\n")),
        ("adb devices -l", Some("List of devices attached\nemulator-5554 offline transport_id:9\n")),
        ("adb -s emulator-5554 emu avd name", Some("Pixel_Booting\nOK\n")),
    ];
    let booting = discover(&responses, &["Pixel_Booting"], 1).await;
    assert_eq!(booting[0].observed_state, DeviceObservedState::Transitioning);
    assert_eq!(booting[0].session_readiness, SessionReadiness::Probing);
    assert_eq!(code(&booting[0]), Some("android_adb_device_unavailable"));
    let hung = discover(&responses, &[], 1).await;
    assert_eq!(hung[0].observed_state, DeviceObservedState::Unavailable);
}

#[test]
fn the_emulator_lock_names_its_process_id() {
    assert_eq!(lock_process_id(b"70595\0"), Some(70595));
    assert_eq!(lock_process_id(b"123\n"), Some(123));
    assert_eq!(lock_process_id(b""), None);
    assert_eq!(lock_process_id(b"abc"), None);
    assert_eq!(lock_process_id(b"0"), None);
}

#[test]
fn a_lock_held_by_a_process_that_is_not_qemu_is_not_a_running_emulator() {
    let directory = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(directory.path().join("Pixel.avd")).unwrap();
    assert!(!is_running("Pixel", directory.path()));
    let mut lock = directory.path().join("Pixel.avd/hardware-qemu.ini.lock");
    if cfg!(windows) {
        std::fs::create_dir(&lock).unwrap();
        lock.push("pid");
    }
    std::fs::write(lock, std::process::id().to_string()).unwrap();
    assert_eq!(lock_holder("Pixel", directory.path()), Some(std::process::id()));
    assert!(!is_running("Pixel", directory.path()));
}

#[tokio::test]
async fn a_missing_system_boot_property_falls_back_to_the_emulator_one_in_discovery() {
    let devices = discover(
        &[
            ("emulator -list-avds", Some("Pixel\n")),
            ("adb devices -l", Some("List of devices attached\nemulator-5554 device\n")),
            ("adb -s emulator-5554 emu avd name", Some("Pixel\n")),
            ("adb -s emulator-5554 shell getprop sys.boot_completed", Some("\n")),
            ("adb -s emulator-5554 shell getprop dev.bootcomplete", Some("1\n")),
            ("adb -s emulator-5554 shell cat /proc/sys/kernel/random/boot_id", Some(BOOT_ID_UPPER)),
        ],
        &[],
        43,
    )
    .await;
    assert_eq!(devices[0].observed_state, DeviceObservedState::Started);
    assert_eq!(devices[0].session_readiness, SessionReadiness::Ready);
    assert_eq!(devices[0].boot_identity.as_deref(), Some(BOOT_ID));
}

#[tokio::test]
async fn a_duplicate_avd_identity_fails_closed_with_sorted_conflict_evidence() {
    let devices = discover(
        &[
            ("emulator -list-avds", Some("Pixel\n")),
            (
                "adb devices -l",
                Some("List of devices attached\nemulator-5556 device transport_id:2\nemulator-5554 device transport_id:1"),
            ),
            ("adb -s emulator-5554 emu avd name", Some("Pixel\n")),
            ("adb -s emulator-5556 emu avd name", Some("Pixel\n")),
            ("adb -s emulator-5554 shell getprop sys.boot_completed", Some("0\n")),
            ("adb -s emulator-5556 shell getprop sys.boot_completed", Some("0\n")),
        ],
        &[],
        7,
    )
    .await;
    assert_eq!(devices.len(), 1);
    assert_eq!(devices[0].observed_state, DeviceObservedState::Unavailable);
    assert_eq!(code(&devices[0]), Some("android_avd_identity_conflict"));
    let fields = &devices[0].diagnostic.as_ref().unwrap().fields;
    assert_eq!(fields.last().unwrap().value, "emulator-5554,emulator-5556");
}

#[tokio::test]
async fn a_failed_per_device_probe_remains_diagnostic_without_hiding_healthy_devices() {
    let devices = discover(
        &[
            ("emulator -list-avds", Some("Healthy\nBroken\n")),
            ("adb devices -l", Some("List of devices attached\nemulator-5554 device\nemulator-5556 device")),
            ("adb -s emulator-5554 emu avd name", Some("Healthy\n")),
            ("adb -s emulator-5554 shell getprop sys.boot_completed", Some("1\n")),
            (
                "adb -s emulator-5554 shell cat /proc/sys/kernel/random/boot_id",
                Some("12345678-1234-4234-8234-123456789abc\n"),
            ),
            ("adb -s emulator-5556 emu avd name", Some("Broken\n")),
            ("adb -s emulator-5556 shell getprop sys.boot_completed", None),
        ],
        &[],
        9,
    )
    .await;
    assert_eq!(by_name(&devices, "Healthy").session_readiness, SessionReadiness::Ready);
    let broken = by_name(&devices, "Broken");
    assert_eq!(broken.observed_state, DeviceObservedState::Transitioning);
    assert_eq!(broken.session_readiness, SessionReadiness::Failed);
    assert_eq!(code(broken), Some("android_boot_readiness_unavailable"));
}

/// Two running Emulators, where the one at `emulator-5554` never answers.
struct OneNeverAnswers {
    script: Script,
    asked: tokio::sync::Notify,
}

impl OneNeverAnswers {
    fn new() -> Self {
        let script = Script::new(&[
            ("emulator -list-avds", Some("Pixel_Saving\nPixel_Ready\n")),
            ("adb devices -l", Some("List of devices attached\nemulator-5554 device\nemulator-5556 device\n")),
            ("adb -s emulator-5556 emu avd name", Some("Pixel_Ready\nOK\n")),
            ("adb -s emulator-5556 shell getprop sys.boot_completed", Some("1\n")),
            ("adb -s emulator-5556 shell cat /proc/sys/kernel/random/boot_id", Some(BOOT_ID_UPPER)),
        ]);
        Self { script, asked: tokio::sync::Notify::new() }
    }
}

impl CommandRunner for &OneNeverAnswers {
    async fn run(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        if command.arguments.iter().any(|argument| argument == "emulator-5554") {
            self.asked.notify_one();
            return std::future::pending().await;
        }
        self.script.run(command, timeout).await
    }
}

#[tokio::test(start_paused = true)]
async fn an_emulator_that_cannot_answer_does_not_hold_the_others() {
    for silent_before_the_question in [true, false] {
        let runner = OneNeverAnswers::new();
        let silent = SilentEmulators::default();
        let tools = HostToolResolution { adb: tool(HostTool::Adb), emulator: tool(HostTool::Emulator) };
        let discovery = EmulatorDiscovery::new(tools, &runner, "/nonexistent/avd".into())
            .with_installed_check(|_, _| true)
            .with_silent(silent.clone());
        let silencing = async {
            if !silent_before_the_question {
                runner.asked.notified().await;
            }
            silent.silence("emulator-5554", "Pixel_Saving")
        };

        let listed = async { tokio::join!(biased; silencing, discovery.discover(7)) };
        let (_silent, devices) = tokio::time::timeout(Duration::from_secs(60), listed).await.unwrap();

        let devices = devices.unwrap();
        let states: Vec<_> =
            devices.iter().map(|device| (device.name.as_str(), device.observed_state, code(device))).collect();
        assert_eq!(
            states,
            [
                ("Pixel_Ready", DeviceObservedState::Started, None),
                ("Pixel_Saving", DeviceObservedState::Transitioning, None),
            ]
        );
        let resolver = EmulatorInstanceResolver::new("adb", &runner).with_silent(silent.clone());
        let ready = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_Ready").unwrap();
        let resolved = tokio::time::timeout(Duration::from_secs(60), resolver.resolve(&ready, None)).await.unwrap();
        assert_eq!(resolved.unwrap().serial, "emulator-5556");
    }
}

#[tokio::test]
async fn an_emulator_answers_again_once_it_is_no_longer_silent() {
    let silent = SilentEmulators::default();
    let silence = silent.silence("emulator-5554", "Pixel");
    assert_eq!(silent.ask("emulator-5554", async { 1 }).await, Err("Pixel".to_owned()));
    assert_eq!(silent.ask("emulator-5556", async { 1 }).await, Ok(1));
    drop(silence);
    assert_eq!(silent.ask("emulator-5554", async { 1 }).await, Ok(1));
}

#[tokio::test]
async fn either_fleet_command_failure_is_a_typed_discovery_error() {
    for failing in ["emulator", "adb"] {
        let responses = [
            ("emulator -list-avds", (failing != "emulator").then_some("Pixel\n")),
            ("adb devices -l", (failing != "adb").then_some("List of devices attached\n")),
        ];
        let error = discover_in(Path::new("/nonexistent/avd"), &responses, &[], &[], 1).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
        assert!(error.retryable);
        assert_eq!(error.details[0].key, "source");
    }
}

#[tokio::test]
async fn an_avd_whose_folder_is_gone_is_not_a_device_unless_an_instance_of_it_runs() {
    let devices = discover_in(
        Path::new("/nonexistent/avd"),
        &[
            ("emulator -list-avds", Some("Healthy\nOrphan\nRunningOrphan\n")),
            ("adb devices -l", Some("List of devices attached\nemulator-5554 offline\n")),
            ("adb -s emulator-5554 emu avd name", Some("RunningOrphan\nOK\n")),
        ],
        &[],
        &["Orphan", "RunningOrphan"],
        3,
    )
    .await
    .unwrap();
    let mut names: Vec<&str> = devices.iter().map(|device| device.name.as_str()).collect();
    names.sort_unstable();
    assert_eq!(names, ["Healthy", "RunningOrphan"]);
}

#[tokio::test]
async fn a_descriptor_takes_name_runtime_and_model_from_the_avd_folder() {
    let home = tempfile::tempdir().unwrap();
    let avds = home.path().join("avd");
    std::fs::create_dir_all(avds.join("Pixel.avd")).unwrap();
    std::fs::write(
        avds.join("Pixel.avd/config.ini"),
        "target=android-36\nhw.device.name=my_phone\navd.ini.displayname = My AVD\n",
    )
    .unwrap();
    std::fs::write(
        home.path().join("devices.xml"),
        "<d:devices xmlns:d=\"x\"><d:device><d:name>My &amp; Phone</d:name><d:id>my_phone</d:id></d:device></d:devices>",
    )
    .unwrap();
    let devices = discover_in(
        &avds,
        &[("emulator -list-avds", Some("Pixel\n")), ("adb devices -l", Some("List of devices attached\n"))],
        &[],
        &[],
        1,
    )
    .await
    .unwrap();
    assert_eq!(devices[0].name, "My AVD");
    assert_eq!(devices[0].runtime, "Android 16 (API 36)");
    assert_eq!(devices[0].hardware_model.as_deref(), Some("my_phone"));
    assert_eq!(devices[0].model_name.as_deref(), Some("My & Phone"));
    assert_eq!(devices[0].manufacturer, None);
}

#[test]
fn avd_installation_reads_the_ini_path_and_falls_back_to_the_avd_folder() {
    let directory = Path::new("/avd");
    let ini = |path: &Path| {
        path.ends_with("Moved.ini").then(|| "avd.ini.encoding=UTF-8\npath=/elsewhere/Moved.avd\n".to_owned())
    };
    let installed =
        |name: &str, existing: &str| is_installed_with(name, directory, &|path| path == Path::new(existing), &ini);
    assert!(installed("Moved", "/elsewhere/Moved.avd/config.ini"));
    assert!(installed("Plain", "/avd/Plain.avd/config.ini"));
    assert!(!is_installed_with("Gone", directory, &|_| false, &ini));
}

#[test]
fn the_target_api_names_the_android_version() {
    assert_eq!(api_label(36), "Android 16 (API 36)");
    assert_eq!(api_label(33), "Android 13 (API 33)");
    assert_eq!(api_label(40), "Android (API 40)");
    assert_eq!(api_level("abi.type=arm64-v8a\ntarget=android-36\n"), Some(36));
    assert_eq!(api_level("image.sysdir.1=system-images/android-34/google_apis/arm64-v8a/\n"), Some(34));
    assert_eq!(api_level("hw.lcd.width=1080\n"), None);
}

#[test]
fn an_avd_read_from_disk_shows_its_version_and_hardware_profile() {
    assert_eq!(
        hardware_model_in_config("hw.device.manufacturer=Google\nhw.device.name=pixel_9_pro_fold\n").as_deref(),
        Some("pixel_9_pro_fold")
    );
    assert_eq!(hardware_model_in_config("hw.device.name=\n"), None);
    assert_eq!(hardware_model_in_config("target=android-36\n"), None);

    let directory = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(directory.path().join("Pixel.avd")).unwrap();
    std::fs::write(
        directory.path().join("Pixel.avd/config.ini"),
        "target=android-35\nhw.device.name = pixel_9_pro_fold\n",
    )
    .unwrap();
    assert_eq!(runtime_label("Pixel", directory.path()), "Android 15 (API 35)");
    assert_eq!(runtime_label("Missing", directory.path()), "Android");
    assert_eq!(hardware_model("Pixel", directory.path()).as_deref(), Some("pixel_9_pro_fold"));
    assert_eq!(hardware_model("Missing", directory.path()), None);
}

#[test]
fn the_avd_directory_follows_the_environment() {
    let home = Path::new("/home/ada");
    assert_eq!(default_avd_directory(&|_| None, home), home.join(".android").join("avd"));
    let sdk_home = |name: &str| (name == "ANDROID_SDK_HOME").then(|| "/s".to_owned());
    assert_eq!(default_avd_directory(&sdk_home, home), Path::new("/s").join(".android").join("avd"));
    let avd_home = |name: &str| (name == "ANDROID_AVD_HOME").then(|| "/a".to_owned());
    assert_eq!(default_avd_directory(&avd_home, home), PathBuf::from("/a"));
}

// Instance resolver

const ADB: &str = "/sdk/platform-tools/adb";
const DEVICE: &str = "android-emulator:Pixel_API_36";

fn device() -> DeviceId {
    DeviceId::parse(DEVICE).unwrap()
}

fn adb(arguments: &str) -> String {
    format!("{ADB} {arguments}")
}

fn ready() -> Vec<(String, Option<&'static str>)> {
    vec![
        (adb("devices -l"), Some("List of devices attached\nemulator-5554 device transport_id:1\n")),
        (adb("-s emulator-5554 emu avd name"), Some("Pixel_API_36\nOK\n")),
        (adb("-s emulator-5554 shell getprop sys.boot_completed"), Some("1\n")),
        (adb("-s emulator-5554 shell cat /proc/sys/kernel/random/boot_id"), Some(BOOT_ID_UPPER)),
    ]
}

fn resolver(responses: Vec<(String, Option<&str>)>) -> EmulatorInstanceResolver<Script> {
    let borrowed: Vec<(&str, Option<&str>)> = responses.iter().map(|(key, value)| (key.as_str(), *value)).collect();
    EmulatorInstanceResolver::new(ADB, Script::new(&borrowed)).with_command_timeout(Duration::from_nanos(123))
}

#[tokio::test]
async fn a_stable_avd_identity_resolves_one_ready_live_serial_with_its_boot_identity() {
    let resolver = resolver(ready());
    let instance = resolver.resolve(&device(), Some(&BOOT_ID.to_uppercase())).await.unwrap();
    assert_eq!(instance.device_id.as_str(), DEVICE);
    assert_eq!(instance.serial, "emulator-5554");
    assert_eq!(instance.boot_identity, BOOT_ID);
    assert_eq!(
        resolver.runner().arguments(),
        [
            "devices -l",
            "-s emulator-5554 emu avd name",
            "-s emulator-5554 shell getprop sys.boot_completed",
            "-s emulator-5554 shell cat /proc/sys/kernel/random/boot_id",
        ]
    );
}

#[tokio::test]
async fn a_missing_system_boot_property_falls_back_to_the_emulator_one_in_resolution() {
    let mut responses = ready();
    responses[2].1 = Some("\n");
    responses.push((adb("-s emulator-5554 shell getprop dev.bootcomplete"), Some("1\n")));
    let resolver = resolver(responses);
    let instance = resolver.resolve(&device(), None).await.unwrap();
    assert_eq!(instance.serial, "emulator-5554");
    assert_eq!(instance.boot_identity, BOOT_ID);
    assert_eq!(
        resolver.runner().arguments(),
        [
            "devices -l",
            "-s emulator-5554 emu avd name",
            "-s emulator-5554 shell getprop sys.boot_completed",
            "-s emulator-5554 shell getprop dev.bootcomplete",
            "-s emulator-5554 shell cat /proc/sys/kernel/random/boot_id",
        ]
    );
}

#[tokio::test]
async fn a_missing_live_avd_mapping_is_device_not_found() {
    let resolver = resolver(vec![
        (adb("devices -l"), Some("List of devices attached\nemulator-5554 device\n")),
        (adb("-s emulator-5554 emu avd name"), Some("Other_AVD\n")),
    ]);
    assert_eq!(resolver.resolve(&device(), None).await.unwrap_err().code, TrailErrorCode::DeviceNotFound);
    assert_eq!(resolver.resolve_lifecycle_serial(&device()).await.unwrap_err().code, TrailErrorCode::DeviceNotFound);
    let foreign = resolver.resolve(&DeviceId::parse("android-device:abc").unwrap(), None).await.unwrap_err();
    assert_eq!(foreign.code, TrailErrorCode::DeviceNotFound);
}

/// The console answers `emu` commands even when the guest hangs, so a stop can still reach it.
#[tokio::test]
async fn a_lifecycle_command_reaches_an_emulator_whose_guest_is_offline() {
    let list = "List of devices attached\nemulator-5554 offline\n";
    let hung =
        resolver(vec![(adb("devices -l"), Some(list)), (adb("-s emulator-5554 emu avd name"), Some("Pixel_API_36\n"))]);
    assert_eq!(hung.resolve_lifecycle_serial(&device()).await.unwrap(), "emulator-5554");

    let gone = resolver(vec![(adb("devices -l"), Some(list)), (adb("-s emulator-5554 emu avd name"), None)]);
    assert_eq!(gone.resolve_lifecycle_serial(&device()).await.unwrap_err().code, TrailErrorCode::DeviceNotFound);
}

#[tokio::test]
async fn two_live_serials_for_the_same_avd_are_device_ambiguous() {
    let resolver = resolver(vec![
        (adb("devices -l"), Some("List of devices attached\nemulator-5556 device\nemulator-5554 device\n")),
        (adb("-s emulator-5554 emu avd name"), Some("Pixel_API_36\n")),
        (adb("-s emulator-5556 emu avd name"), Some("Pixel_API_36\n")),
    ]);
    let error = resolver.resolve(&device(), None).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceAmbiguous);
    assert_eq!(error.details.last().unwrap().value, "emulator-5554,emulator-5556");
}

#[tokio::test]
async fn a_changed_kernel_boot_identity_rejects_a_stale_expected_fence() {
    let error = resolver(ready()).resolve(&device(), Some("11111111-2222-4333-8444-555555555555")).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
}

#[tokio::test]
async fn an_unavailable_state_incomplete_boot_or_invalid_boot_identity_is_device_not_ready() {
    let mut offline = ready();
    offline[0].1 = Some("List of devices attached\nemulator-5554 offline\n");
    let mut booting = ready();
    booting[2].1 = Some("0\n");
    let mut unidentified = ready();
    unidentified[3].1 = Some("not-a-boot-id\n");
    for responses in [offline, booting, unidentified] {
        let error = resolver(responses).resolve(&device(), None).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    }
}

#[tokio::test]
async fn an_adb_command_failure_is_host_transport_unavailable() {
    let resolver = resolver(vec![(adb("devices -l"), None)]);
    assert_eq!(resolver.resolve(&device(), None).await.unwrap_err().code, TrailErrorCode::HostTransportUnavailable);
}

// Control endpoint discovery files

const SAMPLE: &str = r#"emulator.build=16740729
avd.id=Trail_Tools_API_36
port.serial=5554
avd.dir=/Users/dev/.android/avd/Trail_Tools_API_36.avd
cmdline="/Users/dev/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless" "-avd" "Trail_Tools_API_36" "-camera-back" "virtualscene" "-no-window" "-gpu" "host" "-grpc" "8600" "-grpc-use-token"
grpc.token=REDACTED
grpc.port=8600
"#;

const JWT_SAMPLE: &str = r#"emulator.build=16740729
avd.id=Studio_AVD
port.serial=5556
avd.dir=/Users/dev/.android/avd/Studio_AVD.avd
cmdline="/sdk/emulator/emulator" "-avd" "Studio_AVD" "-camera-back" "webcam0"
grpc.port=8554
"#;

#[test]
fn parses_a_trail_booted_emulators_discovery_file() {
    let endpoint = parse_discovery_file(SAMPLE, "pid_12345.ini").unwrap();
    assert_eq!(endpoint.process_id, 12345);
    assert_eq!(endpoint.avd_name, "Trail_Tools_API_36");
    assert_eq!(endpoint.port, 8600);
    assert_eq!(endpoint.token.as_deref(), Some("REDACTED"));
    assert_eq!(endpoint.avd_directory, Some("/Users/dev/.android/avd/Trail_Tools_API_36.avd".into()));
    assert_eq!(endpoint.camera_back(), Some("virtualscene"));
    assert!(endpoint.arguments[0].ends_with("qemu-system-aarch64-headless"));
    assert!(endpoint.arguments.iter().any(|argument| argument == "-grpc-use-token"));
    assert_eq!(endpoint.arguments.len(), 11);
    assert_eq!(endpoint.console_port, Some(5554));
}

#[test]
fn a_jwt_emulator_has_no_token_and_an_empty_token_reads_as_none() {
    let endpoint = parse_discovery_file(JWT_SAMPLE, "pid_7.ini").unwrap();
    assert_eq!(endpoint.token, None);
    assert_eq!(endpoint.port, 8554);
    assert_eq!(endpoint.camera_back(), Some("webcam0"));
    let empty = SAMPLE.replace("grpc.token=REDACTED", "grpc.token=");
    assert_eq!(parse_discovery_file(&empty, "pid_1.ini").unwrap().token, None);
}

#[test]
fn files_without_a_pid_name_avd_or_port_do_not_parse() {
    assert_eq!(parse_discovery_file(SAMPLE, "pid_abc.ini"), None);
    for text in [
        SAMPLE.replace("avd.id=Trail_Tools_API_36\n", ""),
        SAMPLE.replace("grpc.port=8600", ""),
        SAMPLE.replace("grpc.port=8600", "grpc.port=0"),
    ] {
        assert_eq!(parse_discovery_file(&text, "pid_1.ini"), None);
    }
}

#[test]
fn reads_the_console_port_adb_names_the_emulator_by() {
    assert_eq!(console_port("emulator-5560"), Some(5560));
    assert_eq!(console_port("R5CT1234"), None);
    assert_eq!(console_port("emulator-"), None);
}

#[test]
fn an_endpoint_by_serial_matches_the_live_emulator_by_its_console_port() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path();
    std::fs::write(path.join("pid_10.ini"), SAMPLE).unwrap();
    let other = SAMPLE.replace("port.serial=5554", "port.serial=5560").replace("grpc.port=8600", "grpc.port=8660");
    std::fs::write(path.join("pid_20.ini"), other).unwrap();
    let endpoint = endpoint_for_serial("emulator-5560", path, &|_| true).unwrap();
    assert_eq!((endpoint.process_id, endpoint.port), (20, 8660));
    assert_eq!(endpoint_for_serial("emulator-5562", path, &|_| true), None);
    assert_eq!(endpoint_for_serial("emulator-5560", path, &|_| false), None);
}

#[test]
fn cmdline_tokenizing_honors_quotes_and_spaces_inside_them() {
    assert_eq!(tokenize("\"/a b/emu\" \"-avd\" \"X\" -plain \"\""), ["/a b/emu", "-avd", "X", "-plain", ""]);
    assert!(tokenize("").is_empty());
}

#[test]
fn camera_back_is_none_without_the_flag_or_a_value() {
    let mut endpoint = parse_discovery_file(SAMPLE, "pid_1.ini").unwrap();
    endpoint.arguments = vec!["-avd".into(), "A".into()];
    assert_eq!(endpoint.camera_back(), None);
    endpoint.arguments = vec!["-camera-back".into()];
    assert_eq!(endpoint.camera_back(), None);
}

#[test]
fn an_endpoint_skips_dead_pids_and_picks_the_newest_live_file_of_the_avd() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path();
    let write = |name: &str, port: u16, avd: &str, age: u64| {
        let text = SAMPLE
            .replace("grpc.port=8600", &format!("grpc.port={port}"))
            .replace("avd.id=Trail_Tools_API_36", &format!("avd.id={avd}"));
        std::fs::write(path.join(name), text).unwrap();
        let file = std::fs::File::options().write(true).open(path.join(name)).unwrap();
        file.set_modified(SystemTime::now() - Duration::from_secs(age)).unwrap();
    };
    write("pid_100.ini", 8601, "Trail_Tools_API_36", 10); // oldest live
    write("pid_200.ini", 8602, "Trail_Tools_API_36", 5); // newest live
    write("pid_300.ini", 8603, "Trail_Tools_API_36", 1); // newest but dead
    write("pid_400.ini", 8604, "Other", 0);
    std::fs::write(path.join("notes.txt"), "junk").unwrap();

    let endpoint = endpoint_for_avd("Trail_Tools_API_36", path, &|pid| [100, 200, 400].contains(&pid)).unwrap();
    assert_eq!((endpoint.process_id, endpoint.port), (200, 8602));
    assert_eq!(endpoint_for_avd("Trail_Tools_API_36", path, &|_| false), None);
    assert_eq!(endpoint_for_avd("Missing", path, &|_| true), None);
    assert_eq!(endpoint_for_avd("X", &path.join("nope"), &|_| true), None);
}

#[test]
fn the_discovery_directory_depends_on_the_host() {
    let home = Path::new("/home/ada");
    let environment = |name: &str| match name {
        "XDG_RUNTIME_DIR" => Some("/run/user/1".to_owned()),
        "LOCALAPPDATA" => Some("/local".to_owned()),
        _ => None,
    };
    let running = |base: &Path| base.join("avd").join("running");
    assert_eq!(
        discovery_directory(DiscoveryHost::MacOs, &environment, home),
        running(&home.join("Library/Caches/TemporaryItems"))
    );
    assert_eq!(discovery_directory(DiscoveryHost::Linux, &environment, home), running(Path::new("/run/user/1")));
    assert_eq!(discovery_directory(DiscoveryHost::Windows, &environment, home), running(Path::new("/local/Temp")));
    assert_eq!(discovery_directory(DiscoveryHost::Linux, &|_| None, home), running(Path::new("/tmp/android-unknown")));
}

// Device profile names

const PROFILES: &str = r#"<?xml version="1.0"?>
<d:devices xmlns:d="http://schemas.android.com/sdk/devices/7">
    <d:device>
        <d:name>Pixel 8</d:name>
        <d:id>pixel_8</d:id>
        <d:manufacturer>Google</d:manufacturer>
        <d:hardware>
            <d:screen><d:name>ignored</d:name></d:screen>
        </d:hardware>
    </d:device>
    <d:device>
        <d:name>
            Pixel 9 Pro Fold
        </d:name>
        <d:id>pixel_9_pro_fold</d:id>
    </d:device>
    <d:device>
        <d:name>No id</d:name>
    </d:device>
</d:devices>
"#;

fn names(pairs: &[(&str, &str)]) -> ProfileNames {
    pairs.iter().map(|(id, name)| ((*id).to_owned(), (*name).to_owned())).collect()
}

#[test]
fn each_devices_name_is_keyed_by_its_id() {
    assert_eq!(
        parse_profiles(PROFILES.as_bytes()),
        names(&[("pixel_8", "Pixel 8"), ("pixel_9_pro_fold", "Pixel 9 Pro Fold")])
    );
    assert!(parse_profiles(b"not xml").is_empty());
}

#[test]
fn only_the_catalogs_own_xml_entries_are_read_from_the_jar() {
    let entries = [
        "META-INF/MANIFEST.MF",
        "com/android/sdklib/devices/nexus.xml",
        "com/android/sdklib/devices/Device.class",
        "com/android/sdklib/devices/devices.xml",
        "com/android/sdklib/devices/sub/other.xml",
    ];
    assert_eq!(
        catalog_entries(entries),
        ["com/android/sdklib/devices/devices.xml", "com/android/sdklib/devices/nexus.xml"]
    );
}

fn make_jar(sdk: &Path, version: &str) -> PathBuf {
    let lib = sdk.join("cmdline-tools").join(version).join("lib").join("sdklib");
    std::fs::create_dir_all(&lib).unwrap();
    let jar = lib.join("tools.sdklib.jar");
    std::fs::write(&jar, b"").unwrap();
    jar
}

#[test]
fn the_archive_is_cmdline_tools_latest_else_the_newest_versioned_one() {
    let sdk = tempfile::tempdir().unwrap();
    assert_eq!(catalog_archive(sdk.path()), None);
    make_jar(sdk.path(), "9.0");
    let newest = make_jar(sdk.path(), "19.0");
    assert_eq!(catalog_archive(sdk.path()), Some(newest));
    let latest = make_jar(sdk.path(), "latest");
    assert_eq!(catalog_archive(sdk.path()), Some(latest));
}

#[derive(Default)]
struct CountingArchive {
    calls: AtomicUsize,
}

impl ArchiveReader for CountingArchive {
    fn entry_names(&self, _: &Path) -> std::io::Result<Vec<String>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Ok(vec!["META-INF/MANIFEST.MF".into(), "com/android/sdklib/devices/nexus.xml".into()])
    }

    fn read_entry(&self, _: &Path, _: &str) -> std::io::Result<Vec<u8>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Ok(PROFILES.into())
    }
}

#[test]
fn names_come_from_the_jar_once_with_the_users_own_profiles_on_top() {
    let sdk = tempfile::tempdir().unwrap();
    make_jar(sdk.path(), "latest");
    let user = sdk.path().join("devices.xml");
    std::fs::write(
        &user,
        r#"<d:devices xmlns:d="http://schemas.android.com/sdk/devices/7">
             <d:device><d:name>My Pixel</d:name><d:id>pixel_8</d:id></d:device>
             <d:device><d:name>Custom Tablet</d:name><d:id>custom_tablet</d:id></d:device>
           </d:devices>"#,
    )
    .unwrap();
    let catalog = DeviceProfileCatalog::new(CountingArchive::default());
    let sdk_only = catalog.names(sdk.path(), &sdk.path().join("absent.xml"));
    assert_eq!(sdk_only, names(&[("pixel_8", "Pixel 8"), ("pixel_9_pro_fold", "Pixel 9 Pro Fold")]));
    let with_user = catalog.names(sdk.path(), &user);
    assert_eq!(with_user["pixel_8"], "My Pixel");
    assert_eq!(with_user["custom_tablet"], "Custom Tablet");
    assert_eq!(with_user["pixel_9_pro_fold"], "Pixel 9 Pro Fold");
    // One listing and one entry: the second call is served from the cache.
    assert_eq!(catalog.reader().calls.load(Ordering::SeqCst), 2);
}

#[test]
fn a_real_jar_is_read_and_an_unreadable_one_leaves_the_models_unnamed() {
    let sdk = tempfile::tempdir().unwrap();
    let jar = make_jar(sdk.path(), "latest");
    let absent = sdk.path().join("absent.xml");
    assert!(DeviceProfileCatalog::new(ZipArchiveReader).names(sdk.path(), &absent).is_empty());

    let mut writer = zip::ZipWriter::new(std::fs::File::create(jar).unwrap());
    let options = zip::write::SimpleFileOptions::default();
    writer.start_file("com/android/sdklib/devices/nexus.xml", options).unwrap();
    std::io::Write::write_all(&mut writer, PROFILES.as_bytes()).unwrap();
    writer.finish().unwrap();
    assert_eq!(DeviceProfileCatalog::new(ZipArchiveReader).names(sdk.path(), &absent)["pixel_8"], "Pixel 8");
}
