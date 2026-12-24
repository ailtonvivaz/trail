use std::sync::Arc;

use trail_android_emulator::AndroidEmulatorCameraScene;
use trail_base::TrailErrorCode;
use trail_runtime::ScreenRect;
use trail_tools::{BiometricMatchOutcome, BiometricModality, BiometricsToolProvider, ToolCapabilityStatus};

use super::camera_support::CameraControl;
use super::support::{FakeAdb, Outcome, Session, on_device, output, provider, provider_with};
use crate::{AndroidEmulatorToolsProvider, AndroidFingerprintDump};

fn dump(count: i64, accept: i64, reject: i64, authenticating: bool) -> Outcome {
    let operation = if authenticating {
        "{[12] com.android.server.biometrics.sensors.fingerprint.aidl.FingerprintAuthenticationClient, \
         owner=com.example.app}"
    } else {
        "null"
    };
    output(&format!(
        "Dumping for sensorId: 0, provider: FingerprintProvider\nFps state: 0\n\
         {{\"service\":\"FingerprintProvider\\/default\",\"prints\":[{{\"id\":0,\"count\":{count},\
         \"accept\":{accept},\"reject\":{reject},\"acquire\":0,\"lockout\":0}}]}}\n\
         Current operation: {operation}\n"
    ))
}

fn scripted(dumps: impl IntoIterator<Item = Outcome>) -> Arc<FakeAdb> {
    let adb = FakeAdb::new();
    adb.script(on_device(&["shell", "dumpsys", "fingerprint"]), dumps);
    adb
}

fn script_shell(adb: &FakeAdb, command: &str, answer: &str) {
    adb.script(on_device(&["shell", command]), [output(answer)]);
}

fn with_control(adb: Arc<FakeAdb>) -> (AndroidEmulatorToolsProvider, Arc<CameraControl>) {
    let control = CameraControl::new(AndroidEmulatorCameraScene::Off, Vec::new());
    (provider_with(adb, Some(control.clone())), control)
}

fn shell_commands(adb: &FakeAdb) -> Vec<String> {
    adb.arguments().iter().map(|arguments| arguments.join(" ")).collect()
}

#[test]
fn discovery_offers_reads_and_responses_and_enrolling_drives_settings() {
    let biometrics = provider(FakeAdb::new()).biometrics_capability();

    assert_eq!(biometrics.status, ToolCapabilityStatus::Degraded);
    let ids: Vec<_> = biometrics.operations.iter().map(|operation| operation.id.as_str()).collect();
    assert_eq!(ids, ["detect-prompt", "get-enrollment", "match", "non-match", "set-enrollment"]);
    let ready = biometrics.operations.iter().filter(|o| o.status == ToolCapabilityStatus::Ready).count();
    assert_eq!(ready, 4);
    let enroll = &biometrics.operations[4];
    assert_eq!(enroll.status, ToolCapabilityStatus::Degraded);
    assert_eq!(
        enroll.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
        Some("android_biometric_enrollment_drives_settings")
    );
}

#[tokio::test]
async fn the_prompt_sensor_and_enrollment_come_from_the_fingerprint_service() {
    let tools = provider(scripted([dump(1, 0, 0, true)]));
    let session = Session::open().await;
    let context = session.context();

    let prompt = tools.detect_biometric_prompt(&context).await.unwrap();

    assert!(prompt.active);
    assert_eq!(prompt.modality, BiometricModality::Fingerprint);
    assert!(tools.biometric_enrollment(&context).await.unwrap());
    assert_eq!(tools.biometric_sensor(&context).await, Some(BiometricModality::Fingerprint));
}

#[tokio::test]
async fn a_match_touches_finger_one_reads_the_accept_and_lifts() {
    let adb = scripted([dump(1, 0, 0, true), dump(1, 1, 0, false)]);
    let (tools, control) = with_control(adb.clone());
    let session = Session::open().await;

    tools.respond_to_biometric_prompt(BiometricMatchOutcome::Match, &session.context()).await.unwrap();

    assert_eq!(control.fingerprint_calls(), [(1, true), (1, false)]);
    assert!(!adb.arguments().iter().any(|arguments| arguments.contains(&"finger".to_owned())));
}

#[tokio::test]
async fn a_rejected_match_says_so_and_still_lifts() {
    let (tools, control) = with_control(scripted([dump(1, 0, 0, true), dump(1, 0, 1, true)]));
    let session = Session::open().await;

    let error = tools.respond_to_biometric_prompt(BiometricMatchOutcome::Match, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
    assert_eq!(control.fingerprint_calls().last(), Some(&(1, false)));
}

#[tokio::test]
async fn a_non_match_touches_an_unenrolled_finger_and_reads_the_rejection() {
    let (tools, control) = with_control(scripted([dump(1, 0, 0, true), dump(1, 0, 1, true)]));
    let session = Session::open().await;

    tools.respond_to_biometric_prompt(BiometricMatchOutcome::NonMatch, &session.context()).await.unwrap();

    assert_eq!(control.fingerprint_calls().first(), Some(&(10, true)));
}

#[tokio::test]
async fn without_a_prompt_or_an_enrollment_nothing_is_touched() {
    for (answer, code) in [
        (dump(1, 0, 0, false), TrailErrorCode::TargetNotFound),
        (dump(0, 0, 0, true), TrailErrorCode::CapabilityUnavailable),
    ] {
        let (tools, control) = with_control(scripted([answer]));
        let session = Session::open().await;

        let error =
            tools.respond_to_biometric_prompt(BiometricMatchOutcome::Match, &session.context()).await.unwrap_err();

        assert_eq!(error.code, code);
        assert!(control.fingerprint_calls().is_empty());
    }
}

/// The prompt is listed and the service still waits for it to be drawn, as Android 37 reports it.
fn waiting_for_prompt_ui() -> Outcome {
    output(&format!(
        "{COUNTERS}\nCurrent operation: {{[59] com.android.server.biometrics.sensors.fingerprint.aidl.\
         FingerprintAuthenticationClient, proto=3, owner=com.example.app, cookie=1491965122, requestId=17, \
         userId=0}}, State: 4\n"
    ))
}

#[tokio::test]
async fn a_match_waits_until_the_sensor_listens() {
    let adb = scripted([waiting_for_prompt_ui(), waiting_for_prompt_ui(), dump(1, 0, 0, true), dump(1, 1, 0, false)]);
    let (tools, control) = with_control(adb);
    let session = Session::open().await;

    tools.respond_to_biometric_prompt(BiometricMatchOutcome::Match, &session.context()).await.unwrap();

    assert_eq!(control.fingerprint_calls(), [(1, true), (1, false)]);
}

#[tokio::test]
async fn a_prompt_that_closes_before_the_sensor_listens_is_not_touched() {
    let (tools, control) = with_control(scripted([waiting_for_prompt_ui(), dump(1, 0, 0, false)]));
    let session = Session::open().await;

    let error = tools.respond_to_biometric_prompt(BiometricMatchOutcome::Match, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    assert!(control.fingerprint_calls().is_empty());
}

#[tokio::test]
async fn enrolling_an_enrolled_emulator_does_not_open_settings() {
    let adb = scripted([dump(1, 0, 0, false)]);
    let session = Session::open().await;

    let enrolled = provider(adb.clone()).set_biometric_enrollment(true, &session.context()).await.unwrap();

    assert!(enrolled);
    assert!(!shell_commands(&adb).iter().any(|command| command.contains("am start")));
}

/// An emulator with no fingerprint and Trail's PIN. Looking at what is in front sees the launcher
/// `launcher` times, then Settings asking for the PIN `asking` times, then the sensor's screen.
fn enrolling_adb(launcher: usize, asking: usize) -> Arc<FakeAdb> {
    let adb = scripted([dump(0, 0, 0, false), dump(1, 0, 0, false)]);
    script_shell(&adb, "locksettings verify --old 1111 2>&1; true", "Lock credential verified successfully");
    let top = "dumpsys activity activities | grep -m1 -E \"topResumedActivity|ResumedActivity:\"; true";
    let screens = std::iter::repeat_n("com.android.launcher3/.Launcher", launcher)
        .chain(std::iter::repeat_n("com.android.settings/.password.ConfirmLockPassword", asking))
        .chain(["com.android.settings/.FingerprintEnrollFindSensor"])
        .map(output);
    adb.script(on_device(&["shell", top]), screens);
    adb
}

fn typed_pins(adb: &FakeAdb) -> usize {
    adb.count(&on_device(&["shell", "input text 1111"]))
}

/// Each look at the keyguard sees it, `looks` times; then it is gone, unless it `stays`.
fn script_keyguard(adb: &FakeAdb, looks: usize, stays: bool) {
    let shown = std::iter::repeat_n("isKeyguardShowing=true", looks);
    let looks = shown.chain((!stays).then_some("isKeyguardShowing=false")).map(output);
    adb.script(on_device(&["shell", "dumpsys activity activities | grep -m1 isKeyguardShowing; true"]), looks);
}

/// A computer without a GPU: Settings takes longer than 10 s to show its first screen.
#[tokio::test(start_paused = true)]
async fn enrolling_waits_for_a_slow_settings_app() {
    let adb = enrolling_adb(80, 2);
    let session = Session::open().await;

    let enrolled = provider(adb.clone()).set_biometric_enrollment(true, &session.context()).await.unwrap();

    assert!(enrolled);
    assert_eq!(typed_pins(&adb), 1);
}

/// Right after a slow computer starts the emulator, the first PIN each screen gets is lost.
#[tokio::test(start_paused = true)]
async fn enrolling_types_the_pin_again_on_a_screen_that_was_not_ready() {
    // Two looks before the PIN is typed and twenty after it; then those before the second try.
    let adb = enrolling_adb(0, 23);
    script_keyguard(&adb, 24, false);
    let session = Session::open().await;

    let enrolled = provider(adb.clone()).set_biometric_enrollment(true, &session.context()).await.unwrap();

    assert!(enrolled);
    assert_eq!(typed_pins(&adb), 4, "twice on the keyguard and twice in Settings");
}

#[tokio::test(start_paused = true)]
async fn enrolling_types_nothing_once_the_keyguard_is_gone() {
    let adb = enrolling_adb(0, 2);
    script_keyguard(&adb, 1, false);
    let session = Session::open().await;

    assert!(provider(adb.clone()).set_biometric_enrollment(true, &session.context()).await.unwrap());

    assert_eq!(typed_pins(&adb), 1, "only Settings asked for the PIN");
}

#[tokio::test(start_paused = true)]
async fn enrolling_gives_up_on_a_screen_that_keeps_asking() {
    let session = Session::open().await;
    let locked = enrolling_adb(0, 2);
    script_keyguard(&locked, 1, true);
    for (adb, step, opened_settings) in [(locked, "unlock", false), (enrolling_adb(0, 1_000), "screen-lock", true)] {
        let error = provider(adb.clone()).set_biometric_enrollment(true, &session.context()).await.unwrap_err();

        assert_eq!(error.detail_value("reason"), Some("fingerprint_enrollment_stuck"));
        assert_eq!(error.detail_value("step"), Some(step));
        assert_eq!(shell_commands(&adb).iter().any(|command| command.contains("am start")), opened_settings);
    }
}

#[tokio::test]
async fn enrolling_stops_before_settings_on_an_unknown_screen_lock() {
    let adb = scripted([dump(0, 0, 0, false)]);
    script_shell(&adb, "locksettings verify 2>&1; true", "User has a lock credential, but none was provided");
    script_shell(&adb, "locksettings verify --old 1111 2>&1; true", "Old password provided does not match");
    let session = Session::open().await;

    let error = provider(adb.clone()).set_biometric_enrollment(true, &session.context()).await.unwrap_err();

    assert_eq!(error.detail_value("reason"), Some("unknown_screen_lock"));
    let commands = shell_commands(&adb);
    assert!(!commands.iter().any(|command| command.contains("am start") || command.contains("set-pin")));
}

#[tokio::test]
async fn unenrolling_clears_the_lock_then_sets_the_pin_back() {
    let adb = scripted([dump(1, 0, 0, false), dump(0, 0, 0, false)]);
    script_shell(&adb, "locksettings verify --old 1111 2>&1; true", "Lock credential verified successfully");
    let session = Session::open().await;

    let enrolled = provider(adb.clone()).set_biometric_enrollment(false, &session.context()).await.unwrap();

    assert!(!enrolled);
    let commands: Vec<_> = adb.arguments().iter().filter_map(|arguments| arguments.last().cloned()).collect();
    let position = |command: &str| commands.iter().position(|ran| ran == command).unwrap();
    assert!(position("locksettings clear --old 1111") < position("locksettings set-pin 1111"));
}

#[tokio::test]
async fn unenrolling_leaves_an_unknown_screen_lock_alone() {
    let adb = scripted([dump(1, 0, 0, false)]);
    let session = Session::open().await;

    let error = provider(adb.clone()).set_biometric_enrollment(false, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
    assert!(!shell_commands(&adb).iter().any(|command| command.contains("locksettings clear")));
}

#[test]
fn a_report_without_counters_is_a_protocol_mismatch() {
    let error = AndroidFingerprintDump::parse("Fps state: 0\n").unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
}

const COUNTERS: &str =
    r#"{"service":"FingerprintProvider\/default","prints":[{"id":0,"count":1,"accept":0,"reject":0}]}"#;

#[test]
fn the_lock_screens_wait_is_told_apart_from_an_apps_prompt() {
    let parse = |owner: &str| {
        AndroidFingerprintDump::parse(&format!(
            "{COUNTERS}\nCurrent operation: {{[48] com.android.server.biometrics.sensors.fingerprint.aidl.\
             FingerprintAuthenticationClient, proto=3, owner={owner}, cookie=0, requestId=9, userId=0}}, State: 2\n"
        ))
        .unwrap()
    };

    let lock_screen = parse("com.android.systemui");
    assert!(lock_screen.authenticating && lock_screen.authenticating_for_lock_screen);
    let app = parse("com.example.app");
    assert!(app.authenticating && !app.authenticating_for_lock_screen);
}

#[test]
fn settings_enrolling_is_read_from_the_services_operation() {
    let enrolling = AndroidFingerprintDump::parse(&format!(
        "{COUNTERS}\nCurrent operation: {{[35] com.android.server.biometrics.sensors.fingerprint.aidl.\
         FingerprintEnrollClient, proto=2, owner=com.android.settings, cookie=0, requestId=7, userId=0}}, State: 2\n"
    ))
    .unwrap();
    assert!(enrolling.enrolling && !enrolling.authenticating);

    let idle = AndroidFingerprintDump::parse(&format!("{COUNTERS}\nCurrent operation: null\n")).unwrap();
    assert!(!idle.enrolling);
}

#[test]
fn a_new_enrollment_touches_the_next_finger() {
    let finger = AndroidEmulatorToolsProvider::enrollment_finger_id;

    assert_eq!(finger(0), Some(1));
    assert_eq!(finger(1), Some(2));
    assert_eq!(finger(8), Some(9));
    assert_eq!(finger(9), None);
}

fn button(x: f64, y: f64) -> ScreenRect {
    ScreenRect::new(x, y, 94.0, 50.0).unwrap()
}

#[test]
fn the_intros_primary_button_is_the_right_most_of_the_footer() {
    let by_place = [button(40.0, 829.0), button(296.0, 829.0)];
    let frame = AndroidEmulatorToolsProvider::enrollment_primary_button_among(&by_place).unwrap();
    assert_eq!(frame.x, 296.0);

    let with_higher = [button(330.0, 400.0), button(296.0, 830.0), button(40.0, 826.0)];
    let frame = AndroidEmulatorToolsProvider::enrollment_primary_button_among(&with_higher).unwrap();
    assert_eq!((frame.x, frame.y), (296.0, 830.0));
    assert_eq!(AndroidEmulatorToolsProvider::enrollment_primary_button_among(&[]), None);
}

#[test]
fn buttons_are_read_by_the_role_the_runner_gives_them() {
    let nodes = [
        (Some("StaticText"), Some(true), Some(button(16.0, 17.0))),
        (Some("Button"), Some(true), Some(button(20.0, 830.0))),
        (Some("Button"), Some(true), Some(button(303.0, 830.0))),
        (Some("button"), Some(true), Some(button(330.0, 830.0))),
    ];

    let frame = AndroidEmulatorToolsProvider::enrollment_primary_button_frame(nodes).unwrap();

    assert_eq!(frame.x, 303.0);
}

#[test]
fn the_enrollments_root_task_is_found_in_the_stack_list() {
    let list = "RootTask id=40 bounds=[0,0][1080,2400] displayId=0 userId=0\n  \
        taskId=40: com.example.app/com.example.app.MainActivity visible=false\n\
        RootTask id=7 bounds=[0,0][1080,2400] displayId=0 userId=0\n  \
        taskId=7: com.android.settings/com.android.settings.Settings visible=false\n\
        RootTask id=42 bounds=[0,0][1080,2400] displayId=0 userId=0\n  \
        taskId=42: com.android.settings/com.android.settings.biometrics.fingerprint.FingerprintEnroll visible=true\n";

    assert_eq!(AndroidEmulatorToolsProvider::enrollment_root_task_id(list), Some(42));
    let other = "RootTask id=1\n  taskId=2: launcher/x";
    assert_eq!(AndroidEmulatorToolsProvider::enrollment_root_task_id(other), None);
}
