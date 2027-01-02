use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use futures_util::FutureExt as _;
use time::OffsetDateTime;
use tokio::sync::Mutex as AsyncMutex;
use trail_android::device_restore::{android_accessibility_key, android_accessibility_setting};
use trail_android::{
    AndroidAccessibilityRestore, AndroidClipboardRestore, AndroidDevServerReverseLedger, AndroidSettingRestoreOperation,
};
use trail_android_runner::AndroidRunnerClipboardToolsConnection;
use trail_android_stream::{
    AndroidScrcpyControlMessage, AndroidScrcpyInputDriver, AndroidScrcpyKeyAction, AndroidScrcpyKeycode,
    AndroidScrcpyMetaState,
};
use trail_application::{ApplicationConnection, ApplicationContextConnection, ApplicationLaunchOptions};
use trail_device::{
    DeviceLockErrors, DeviceRestoreEntry, DeviceRestoreKey, DeviceRestoreLifetime, DeviceRestoreProcess,
    DeviceRestoring,
};
use trail_runtime::{
    ApplicationSurface, ConfirmableEffect, ElementGrounding, ElementTarget, ElementTargetSelectors,
    HardwareButtonPhase, InputConnection, InputDuration, InputKey, InputKeyModifier, InteractivePointerPhase,
    PerceptionRole, PhysicalInputAction, PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest,
};

use trail_base::testing::FakeRuntimeClock;

use super::keys::AndroidLockScreenKeys;
use super::*;
use crate::test_support::*;

use InteractivePointerPhase::{Began, Cancelled, Ended, Moved};

fn typed(id: &str, text: &str) -> PlatformInputActionRequest {
    request(id, PhysicalInputAction::TypeFocused { text: text.to_owned() })
}

fn element(id: &str, action: PlatformElementInputAction) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: id.to_owned(),
        action: PlatformInputAction::Element(action),
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: None,
    }
}

fn target(identifier: &str, role: Option<PerceptionRole>) -> ElementTarget {
    ElementTarget::new(ElementTargetSelectors {
        accessibility_identifier: Some(identifier.to_owned()),
        role,
        ..ElementTargetSelectors::default()
    })
    .expect("a target")
}

fn element_tap() -> PlatformInputActionRequest {
    element(
        "a2",
        PlatformElementInputAction::Tap { application_id: APPLICATION.to_owned(), target: target("go", None) },
    )
}

fn perception() -> PerceptionRequest {
    PerceptionRequest::new(APPLICATION).expect("a request")
}

async fn activated(shell: &Arc<DeviceShell>) -> (Arc<AndroidDeviceSessionConnection>, Arc<FakeRunner>) {
    let connection = make_connection(shell);
    let runner = FakeRunner::new();
    connection.activate_runner(runner.clone()).await;
    (connection, runner)
}

#[test]
fn recorded_keyguard_lines_read_as_unlocked_and_as_locked_with_the_screen_off() {
    let unlocked = AndroidKeyguardObservation::parse(UNLOCKED_KEYGUARD).expect("readable");
    assert_eq!(
        unlocked,
        AndroidKeyguardObservation { keyguard_showing: false, device_locked: Some(false), screen_on: Some(true) }
    );
    assert_eq!(unlocked.lock_state(), DeviceLockState::Unlocked);
    let locked = AndroidKeyguardObservation::parse(LOCKED_KEYGUARD).expect("readable");
    assert_eq!(
        locked,
        AndroidKeyguardObservation { keyguard_showing: true, device_locked: Some(true), screen_on: Some(false) }
    );
    assert_eq!(locked.lock_state(), DeviceLockState::Locked);
}

#[test]
fn an_answer_without_the_keyguard_line_is_unreadable_not_unlocked() {
    assert_eq!(AndroidKeyguardObservation::parse("Can't find service: window\n"), None);
}

#[tokio::test]
async fn a_directed_edit_stays_on_its_runner_target_even_after_a_refusal() {
    let shell = DeviceShell::new();
    let (connection, runner) = activated(&shell).await;
    assert_eq!(connection.element_grounding(), ElementGrounding::Runtime);
    let email = target("email", Some(PerceptionRole::TextField));
    let actions = [
        PlatformElementInputAction::Fill {
            application_id: APPLICATION.to_owned(),
            target: email.clone(),
            text: "A".to_owned(),
        },
        PlatformElementInputAction::Type {
            application_id: APPLICATION.to_owned(),
            target: email,
            text: "B".to_owned(),
        },
    ];
    for action in &actions {
        connection.perform_input(element("edit", action.clone())).await.expect("performed");
    }
    let refusal = TrailError::new(TrailErrorCode::TargetNotActionable, "The field lost focus.");
    runner.fail_inputs(refusal.clone());
    for action in &actions {
        assert_eq!(connection.perform_input(element("refuse", action.clone())).await.unwrap_err(), refusal);
    }
    assert_eq!(runner.inputs(), actions.map(PlatformInputAction::Element).to_vec());
    assert_eq!(shell.socket_commands(), Vec::<String>::new());
    connection.shutdown().await;
}

#[tokio::test]
async fn the_lock_screen_locks_the_session_covers_the_app_in_the_context_and_comes_off_with_it() {
    let shell = DeviceShell::new();
    let (connection, runner) = activated(&shell).await;
    eventually(|| runner.is_subscribed()).await;
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Unlocked);
    let surface = || async { connection.reconcile_application_context().await.expect("context").surface };
    assert_eq!(surface().await, ApplicationSurface::Application(APPLICATION.to_owned()));

    let mut changes = connection.device_lock_changes().await.expect("changes");
    shell.set_keyguard(LOCKED_KEYGUARD);
    runner.push_screen_change();
    changes.next().await;
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Locked);
    assert_eq!(
        surface().await,
        ApplicationSurface::SystemUi { owner: Some(AndroidKeyguardObservation::KEYGUARD_OWNER.to_owned()) }
    );

    // What needs the app is refused with the lock reason; a tap still reaches the screen.
    assert_eq!(
        connection.capture_perception(&perception()).await.unwrap_err(),
        TrailError::device_locked("perception")
    );
    assert_eq!(connection.perform_input(element_tap()).await.unwrap_err(), TrailError::device_locked("input"));
    assert_eq!(
        connection.launch_application(APPLICATION, ApplicationLaunchOptions::default()).await.unwrap_err(),
        TrailError::device_locked("launchApplication")
    );
    connection.perform_input(tap()).await.expect("a tap reaches the lock screen");
    assert_eq!(runner.inputs().len(), 1);
    assert_eq!(runner.perceptions(), 0);

    shell.set_keyguard(UNLOCKED_KEYGUARD);
    runner.push_screen_change();
    changes.next().await;
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Unlocked);
    assert_eq!(surface().await, ApplicationSurface::Application(APPLICATION.to_owned()));
    connection.perform_input(element_tap()).await.expect("performed");
    assert_eq!(runner.inputs().len(), 2);
    connection.shutdown().await;
}

#[tokio::test]
async fn a_push_that_arrives_during_a_keyguard_read_is_never_lost() {
    let shell = DeviceShell::new();
    shell.set_keyguard(LOCKED_KEYGUARD);
    let clock = Arc::new(FakeRuntimeClock::new(1_000_000_000));
    let connection = make_connection_with(&shell, |parts| parts.clock = clock.clone());
    let runner = FakeRunner::new();
    connection.activate_runner(runner.clone()).await;
    eventually(|| runner.is_subscribed()).await;
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Locked);
    let reads_before = shell.keyguard_reads();

    let mut changes = connection.device_lock_changes().await.expect("changes");
    // The read the first push starts parks mid-flight, seeing the keyguard still up (the unlock
    // animation); the unlock's own push lands while it is parked.
    shell.hold_reads(true);
    runner.push_screen_change();
    eventually(|| shell.is_read_parked()).await;
    shell.set_keyguard(UNLOCKED_KEYGUARD);
    runner.push_screen_change();
    shell.hold_reads(false);
    shell.release_read();

    // The parked read answers locked (no change); the trailing push reads once more after the
    // spacing between reads: unlocked.
    clock.advance_to_sleep_until(1_300_000_000).await;
    changes.next().await;
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Unlocked);
    assert_eq!(shell.keyguard_reads(), reads_before + 2);
    connection.shutdown().await;
}

#[tokio::test]
async fn a_swipe_keyguard_going_away_over_an_unlocked_device_is_a_signal_too() {
    let shell = DeviceShell::new();
    let (connection, runner) = activated(&shell).await;
    eventually(|| runner.is_subscribed()).await;
    let mut changes = connection.device_lock_changes().await.expect("changes");
    shell.set_keyguard(&UNLOCKED_KEYGUARD.replace("isKeyguardShowing=false", "isKeyguardShowing=true"));
    runner.push_screen_change();
    // Returns only if the keyguard coming up notified the lock observers.
    assert_eq!(changes.next().await, Some(()));
    connection.shutdown().await;
}

#[tokio::test]
async fn before_the_first_unlock_there_is_no_runner_locked_then_unlocking_then_the_keyguards() {
    let shell = DeviceShell::new();
    let hub = ControlRecordingHub::new();
    let connection = make_connection_with(&shell, |parts| parts.stream_hub = Some(hub.clone()));
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Locked);
    // No Runner yet: a touch goes through the mirror's control socket (scrcpy), down then up in
    // the encoded frame's pixels; the PIN's keys go through adb.
    connection.perform_input(tap()).await.expect("performed");
    let messages = hub.messages();
    assert_eq!(messages.len(), 2);
    assert!(messages.iter().all(|message| message.len() == 32 && message[0] == 2));
    connection.perform_input(typed("p", "2580")).await.expect("performed");
    assert_eq!(shell.socket_commands(), ["input text '2580'"]);
    connection.ping().await.expect("the host answers");

    let mut changes = connection.device_lock_changes().await.expect("changes");
    connection.begin_unlocking();
    changes.next().await;
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Unlocking);
    assert_eq!(
        connection.capture_perception(&perception()).await.unwrap_err(),
        TrailError::device_unlocking("perception")
    );

    connection.activate_runner(FakeRunner::new()).await;
    changes.next().await;
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Unlocked);
    assert_eq!(shell.keyguard_reads(), 1);
    connection.shutdown().await;
}

#[tokio::test]
async fn before_the_runner_touches_go_through_scrcpy_and_protected_screens_capture_black() {
    let hub = ControlRecordingHub::new();
    let connection = make_connection_with(&DeviceShell::new(), |parts| parts.stream_hub = Some(hub.clone()));
    assert!(!connection.capture_shows_protected_screens());
    for (sequence, phase) in [(1, Began), (2, Ended)] {
        connection
            .perform_interactive_pointer(pointer_frame("g", sequence, &[(0, phase, 0.25, 0.75)]))
            .await
            .expect("sent");
    }
    // MotionEvent DOWN then UP at (180, 1200) of the 720x1600 frame.
    let messages = hub.messages();
    assert_eq!(messages.iter().map(|message| message[1]).collect::<Vec<_>>(), [0, 1]);
    assert!(messages.iter().all(|message| message[10..14] == [0, 0, 0, 180]));
    assert!(messages.iter().all(|message| message[14..18] == [0, 0, 0x04, 0xB0]));
    connection.shutdown().await;
}

fn bytes_at(hub: &ControlRecordingHub, index: usize) -> Vec<u8> {
    hub.messages().iter().map(|message| message[index]).collect()
}

#[tokio::test]
async fn a_finger_that_joins_a_runner_gesture_cancels_it_and_continues_on_scrcpy() {
    let hub = ControlRecordingHub::new();
    let runner = FakeRunner::new();
    let connection = make_connection_with(&DeviceShell::new(), |parts| parts.stream_hub = Some(hub.clone()));
    connection.activate_runner(runner.clone()).await;
    let send = |sequence, fingers: &'static [(u8, InteractivePointerPhase, f64, f64)]| {
        let connection = connection.clone();
        async move { connection.perform_interactive_pointer(pointer_frame("g", sequence, fingers)).await.expect("sent") }
    };

    send(1, &[(0, Began, 0.25, 0.75)]).await;
    send(2, &[(0, Moved, 0.30, 0.70)]).await;
    assert_eq!(runner.pointer_events().len(), 2);
    assert!(hub.messages().is_empty());

    // The second finger comes down: the Runner's finger is cancelled where it was, and both
    // fingers begin on scrcpy.
    send(3, &[(0, Moved, 0.31, 0.69), (1, Began, 0.60, 0.40)]).await;
    let runner_events = runner.pointer_events();
    assert_eq!(runner_events.len(), 3);
    assert_eq!(runner_events[2].contacts, pointer_frame("g", 3, &[(0, Cancelled, 0.30, 0.70)]).contacts);
    assert_eq!(bytes_at(&hub, 1), [0, 0]);
    assert_eq!(bytes_at(&hub, 9), [0, 1]);

    // The gesture stays on scrcpy: finger 0 lifts while finger 1 goes on, then it lifts.
    send(4, &[(0, Moved, 0.32, 0.68), (1, Moved, 0.61, 0.41)]).await;
    send(5, &[(0, Ended, 0.32, 0.68), (1, Moved, 0.62, 0.42)]).await;
    send(6, &[(1, Ended, 0.62, 0.42)]).await;
    assert_eq!(runner.pointer_events().len(), 3);
    // Moves go first in a frame; the lifts follow.
    assert_eq!(bytes_at(&hub, 1), [0, 0, 2, 2, 2, 1, 1]);
    assert_eq!(bytes_at(&hub, 9), [0, 1, 0, 1, 1, 0, 1]);
    connection.shutdown().await;
}

#[tokio::test]
async fn a_gesture_that_begins_with_two_fingers_goes_to_scrcpy_and_a_cancel_is_one_action_cancel() {
    let hub = ControlRecordingHub::new();
    let runner = FakeRunner::new();
    let connection = make_connection_with(&DeviceShell::new(), |parts| parts.stream_hub = Some(hub.clone()));
    connection.activate_runner(runner.clone()).await;

    for (sequence, phase) in [(1, Began), (2, Cancelled)] {
        connection
            .perform_interactive_pointer(pointer_frame("g", sequence, &[(0, phase, 0.3, 0.5), (1, phase, 0.6, 0.5)]))
            .await
            .expect("sent");
    }
    assert!(runner.pointer_events().is_empty());
    assert_eq!(bytes_at(&hub, 1), [0, 0, 3]);
    // The next gesture is free to start on the Runner again.
    connection.perform_interactive_pointer(pointer_frame("h", 1, &[(0, Began, 0.5, 0.5)])).await.expect("sent");
    assert_eq!(runner.pointer_events().len(), 1);
    connection.shutdown().await;
}

// Regression test for https://github.com/ailtonvivaz/trail/issues/85
#[tokio::test]
async fn with_talkback_exploring_by_touch_every_finger_goes_to_trails_touch_screen() {
    let shell = DeviceShell::new();
    shell.turn_talkback_on();
    let hub = ControlRecordingHub::new();
    let runner = FakeRunner::new();
    let connection = make_connection_with(&shell, |parts| parts.stream_hub = Some(hub.clone()));
    connection.activate_runner(runner.clone()).await;

    let result = connection.perform_input(tap()).await.expect("performed");
    assert_eq!(result.touches.len(), 1);
    for (sequence, phase, x) in [(1, Began, 0.3), (2, Moved, 0.6), (3, Ended, 0.6)] {
        connection
            .perform_interactive_pointer(pointer_frame("g", sequence, &[(0, phase, x, 0.5)]))
            .await
            .expect("sent");
    }

    assert!(runner.pointer_events().is_empty());
    // The touch screen once, the tap's down and up, then the gesture's three frames.
    assert_eq!(bytes_at(&hub, 0), [12, 13, 13, 13, 13, 13]);
    assert_eq!(hub.messages().iter().skip(1).map(|message| message[5]).collect::<Vec<_>>(), [1, 0, 1, 1, 0]);
    connection.shutdown().await;
}

#[tokio::test]
async fn shutdown_lifts_a_finger_still_down_on_trails_touch_screen() {
    let shell = DeviceShell::new();
    shell.turn_talkback_on();
    let hub = ControlRecordingHub::new();
    let connection = make_connection_with(&shell, |parts| parts.stream_hub = Some(hub.clone()));
    connection.activate_runner(FakeRunner::new()).await;
    connection.perform_interactive_pointer(pointer_frame("g", 1, &[(0, Began, 0.3, 0.5)])).await.expect("sent");
    connection.shutdown().await;
    assert_eq!(hub.messages().iter().skip(1).map(|message| message[5]).collect::<Vec<_>>(), [1, 0]);
}

#[tokio::test]
async fn shutdown_lifts_every_finger_still_down_on_scrcpy() {
    let hub = ControlRecordingHub::new();
    let connection = make_connection_with(&DeviceShell::new(), |parts| parts.stream_hub = Some(hub.clone()));
    connection
        .perform_interactive_pointer(pointer_frame("g", 1, &[(0, Began, 0.3, 0.5), (3, Began, 0.6, 0.5)]))
        .await
        .expect("sent");
    connection.shutdown().await;
    assert_eq!(bytes_at(&hub, 1), [0, 0, 1, 1]);
    assert_eq!(bytes_at(&hub, 9), [0, 3, 0, 3]);
}

#[tokio::test]
async fn without_a_mirror_the_stream_and_touches_before_the_runner_are_unavailable() {
    let connection = make_connection(&DeviceShell::new());
    assert!(connection.open_screen_stream().await.is_err());
    assert_eq!(connection.perform_input(tap()).await.unwrap_err().code, TrailErrorCode::CapabilityUnavailable);
    connection.shutdown().await;
}

#[tokio::test]
async fn a_runner_that_cannot_start_after_the_unlock_fails_the_sessions_ping() {
    let connection = make_connection(&DeviceShell::new());
    connection.begin_unlocking();
    connection.fail_runner(TrailError::new(TrailErrorCode::RunnerUnavailable, "no runner"));
    assert!(connection.ping().await.is_err());
    connection.shutdown().await;
}

#[tokio::test]
async fn the_pin_goes_to_the_lock_screen_through_adb_keys_when_the_runner_cannot_type_there() {
    let shell = DeviceShell::new();
    shell.set_keyguard(LOCKED_KEYGUARD);
    let connection = make_connection(&shell);
    let runner = FakeRunner::new();
    runner.set_refuses_typing();
    connection.activate_runner(runner.clone()).await;
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Locked);

    connection.perform_input(typed("p", "1234")).await.expect("typed by adb");
    let enter = request("r", PhysicalInputAction::PressKey { key: InputKey::Return, modifiers: Default::default() });
    connection.perform_input(enter).await.expect("performed");
    assert_eq!(shell.socket_commands(), ["input text '1234'"]);
    assert_eq!(runner.inputs().len(), 1);

    // Unlocked, a refused typing stays the Runner's answer: adb never types into an app.
    shell.set_keyguard(UNLOCKED_KEYGUARD);
    connection.refresh_keyguard().await;
    assert!(connection.perform_input(typed("q", "1234")).await.is_err());
    assert_eq!(shell.socket_commands().len(), 1);
    connection.shutdown().await;
}

#[test]
fn lock_screen_typing_is_quoted_for_the_device_shell_spaces_as_percent_s() {
    let text =
        |text: &str| AndroidLockScreenKeys::shell_command(&PhysicalInputAction::TypeFocused { text: text.to_owned() });
    let key = |key, modifiers: &[InputKeyModifier]| {
        AndroidLockScreenKeys::shell_command(&PhysicalInputAction::PressKey {
            key,
            modifiers: modifiers.iter().copied().collect(),
        })
    };
    assert_eq!(text("a b'c").as_deref(), Some(r"input text 'a%sb'\''c'"));
    assert_eq!(text("é"), None);
    // `input text` reads `%s` as a space: a credential with `%` would be typed wrong.
    assert_eq!(text("ab%sc"), None);
    assert_eq!(key(InputKey::DeleteBackward, &[]).as_deref(), Some("input keyevent 67"));
    // `input keyevent` carries no meta state: a chord is never sent that way.
    assert_eq!(key(InputKey::Return, &[InputKeyModifier::Shift]), None);
}

#[test]
fn a_key_with_modifiers_is_modifier_edges_around_the_key_with_the_meta_state_growing_and_shrinking() {
    use AndroidScrcpyKeyAction::{Down, Up};
    use AndroidScrcpyKeycode::{Enter, MetaLeft, ShiftLeft};

    let keycode =
        |action, keycode, meta_state| AndroidScrcpyControlMessage::Keycode { action, keycode, repeat: 0, meta_state };
    assert_eq!(
        AndroidScrcpyInputDriver::key_messages(InputKey::Return, &Default::default()),
        [keycode(Down, Enter, 0), keycode(Up, Enter, 0)]
    );
    let shift = AndroidScrcpyMetaState::SHIFT;
    let both = AndroidScrcpyMetaState::SHIFT | AndroidScrcpyMetaState::META;
    let chord = [InputKeyModifier::Command, InputKeyModifier::Shift].into_iter().collect();
    assert_eq!(
        AndroidScrcpyInputDriver::key_messages(InputKey::Return, &chord),
        [
            keycode(Down, ShiftLeft, shift),
            keycode(Down, MetaLeft, both),
            keycode(Down, Enter, both),
            keycode(Up, Enter, both),
            keycode(Up, MetaLeft, shift),
            keycode(Up, ShiftLeft, 0),
        ]
    );
}

fn detail(error: &TrailError, key: &str) -> Option<String> {
    error.details.iter().find(|detail| detail.key == key).map(|detail| detail.value.clone())
}

#[tokio::test]
async fn a_runner_that_drops_with_its_cable_says_device_disconnected_not_runner_unavailable() {
    let lost = Arc::new(AtomicBool::new(false));
    let connection = make_connection_losing_route(&DeviceShell::new(), lost.clone());
    let runner = FakeRunner::new();
    connection.activate_runner(runner.clone()).await;
    runner.close_socket();

    // Route still listed (the Runner died on its own): the Runner's error stays.
    assert_eq!(connection.ping().await.unwrap_err().code, TrailErrorCode::RunnerUnavailable);

    lost.store(true, Ordering::SeqCst);
    for error in [connection.ping().await.unwrap_err(), connection.perform_input(tap()).await.unwrap_err()] {
        assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
        assert_eq!(detail(&error, "reason").as_deref(), Some("device_disconnected"));
    }
    connection.shutdown().await;
}

#[tokio::test]
async fn an_ordinary_failure_answers_at_once_without_asking_for_the_route() {
    let checks = Arc::new(AtomicUsize::new(0));
    let counted = checks.clone();
    let connection = make_connection_with(&DeviceShell::new(), |parts| {
        parts.route_lost = Arc::new(move || {
            counted.fetch_add(1, Ordering::SeqCst);
            async { true }.boxed()
        });
    });
    let runner = FakeRunner::new();
    connection.activate_runner(runner.clone()).await;
    runner.fail_inputs(TrailError::new(TrailErrorCode::TargetNotActionable, "covered"));
    assert_eq!(connection.perform_input(tap()).await.unwrap_err().code, TrailErrorCode::TargetNotActionable);
    assert_eq!(checks.load(Ordering::SeqCst), 0);
    connection.shutdown().await;
}

#[tokio::test]
async fn a_tap_without_outcome_when_the_cable_goes_stays_action_outcome_unknown_never_retryable() {
    let connection = make_connection_losing_route(&DeviceShell::new(), Arc::new(AtomicBool::new(true)));
    let runner = FakeRunner::new();
    connection.activate_runner(runner.clone()).await;
    runner.fail_inputs(TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "no answer").retryable(false));
    let error = connection.perform_input(tap()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(!error.retryable);
    assert!(error.is_device_disconnection());
    connection.shutdown().await;
}

#[tokio::test]
async fn shutdown_asks_lock_observers_to_read_once_more_before_the_signal_ends() {
    let shell = DeviceShell::new();
    let (connection, _) = activated(&shell).await;
    let mut changes = connection.device_lock_changes().await.expect("changes");
    // What the activation itself signalled.
    while changes.try_next().is_some() {}
    connection.shutdown().await;
    assert_eq!(changes.next().await, Some(()));
    assert_eq!(changes.next().await, None);
}

#[tokio::test]
async fn shake_has_no_channel_on_a_physical_device() {
    let (connection, _) = activated(&DeviceShell::new()).await;
    let error = connection.perform_input(request("s", PhysicalInputAction::Shake)).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(detail(&error, "reason").as_deref(), Some("physical_unsupported"));
    connection.shutdown().await;
}

fn press(id: &str, button: HardwareButton, milliseconds: u64) -> PlatformInputActionRequest {
    let hold = InputDuration::new(milliseconds).expect("a duration");
    request(id, PhysicalInputAction::PressButton { button, hold })
}

#[tokio::test]
async fn hardware_buttons_are_adb_key_events_short_and_long_even_while_locked() {
    let shell = DeviceShell::new();
    let clock = Arc::new(FakeRuntimeClock::new(1_000_000_000));
    // Starts locked (no Runner): hardware buttons still work.
    let connection = make_connection_with(&shell, |parts| parts.clock = clock.clone());

    for request in [
        press("b1", HardwareButton::VolumeUp, 100),
        press("b2", HardwareButton::Power, 600),
        press("b3", HardwareButton::CameraControl, 100),
    ] {
        connection.perform_input(request).await.expect("performed");
    }

    // Live down/up edges measure the hold: under 500 ms is short, from 500 ms on is --longpress.
    for (button, held) in [(HardwareButton::VolumeDown, 120_000_000), (HardwareButton::Power, 550_000_000)] {
        connection.perform_hardware_button(button, HardwareButtonPhase::Down).await.expect("down");
        clock.advance_by(held);
        connection.perform_hardware_button(button, HardwareButtonPhase::Up).await.expect("up");
    }

    assert_eq!(
        shell.socket_commands(),
        [
            "input keyevent 24",
            "input keyevent --longpress 26",
            "input keyevent 27",
            "input keyevent 25",
            "input keyevent --longpress 26",
        ]
    );

    // Android has no Action button: refused as input unsupported on both input paths.
    let live = connection.perform_hardware_button(HardwareButton::Action, HardwareButtonPhase::Down).await;
    assert_eq!(live.unwrap_err().code, TrailErrorCode::InputUnsupported);
    let pressed = connection.perform_input(press("b4", HardwareButton::Action, 100)).await;
    assert_eq!(pressed.unwrap_err().code, TrailErrorCode::InputUnsupported);
    connection.shutdown().await;
}

// Erasing app data needs the person's yes

fn binding(confirm: bool) -> (SessionConnectionContext, Arc<std::sync::Mutex<Vec<ConfirmableEffect>>>) {
    let asked = Arc::new(std::sync::Mutex::new(Vec::new()));
    let record = asked.clone();
    let context = SessionConnectionContext::new(
        Arc::new(|| async { None }.boxed()),
        Arc::new(move |request| {
            lock(&record).push(request.effect.clone());
            async move { if confirm { Ok(()) } else { Err(request.required_error()) } }.boxed()
        }),
    );
    (context, asked)
}

async fn erasures(connection: &AndroidDeviceSessionConnection) -> Vec<TrailResult<()>> {
    vec![
        connection.uninstall_application(APPLICATION).await,
        connection.reset_application(APPLICATION).await,
        connection.clear_application_data(APPLICATION).await,
    ]
}

/// The commands sent to the device that name the application.
fn erasing_commands(shell: &DeviceShell) -> Vec<Vec<String>> {
    shell.command_log().into_iter().filter(|command| command.join(" ").contains(APPLICATION)).collect()
}

#[tokio::test]
async fn without_a_bound_session_erasing_refuses_and_nothing_reaches_the_device() {
    let shell = DeviceShell::new();
    let connection = make_connection(&shell);
    for outcome in erasures(&connection).await {
        assert_eq!(outcome.unwrap_err().code, TrailErrorCode::ConfirmationRequired);
    }
    assert_eq!(erasing_commands(&shell), Vec::<Vec<String>>::new());
}

#[tokio::test]
async fn each_erase_asks_the_session_with_its_effect_and_a_refusal_leaves_the_device_untouched() {
    let shell = DeviceShell::new();
    let connection = make_connection(&shell);
    let (context, asked) = binding(false);
    connection.bind_session(context);
    for outcome in erasures(&connection).await {
        assert!(outcome.is_err());
    }
    assert_eq!(
        *lock(&asked),
        [
            ConfirmableEffect::APPLICATION_UNINSTALL,
            ConfirmableEffect::APPLICATION_RESET,
            ConfirmableEffect::APPLICATION_RESET,
        ]
    );
    assert_eq!(erasing_commands(&shell), Vec::<Vec<String>>::new());
}

#[tokio::test]
async fn once_the_session_confirmed_clearing_data_goes_on_to_the_device() {
    let shell = DeviceShell::new();
    let connection = make_connection(&shell);
    let (context, _) = binding(true);
    connection.bind_session(context);
    // The fake shell does not answer the app commands; only a confirmation refusal is wrong here.
    if let Err(error) = connection.clear_application_data(APPLICATION).await {
        assert_ne!(error.code, TrailErrorCode::ConfirmationRequired);
    }
    assert!(!erasing_commands(&shell).is_empty());
}

// Restore ledger entries: clipboard and accessibility

/// Records the shell lines the restore runs and answers like an adb shell: the line succeeds (its
/// marker is echoed) unless the test says the device refused it.
struct RecordingRestoreShell {
    commands: AsyncMutex<Vec<String>>,
    succeeds: bool,
}

impl RecordingRestoreShell {
    fn new(succeeds: bool) -> Arc<Self> {
        Arc::new(Self { commands: AsyncMutex::default(), succeeds })
    }
}

#[async_trait]
impl AndroidDeviceShellRunning for RecordingRestoreShell {
    async fn run(&self, _adb_serial: &str, command: &str, _timeout: Duration) -> Result<String, AdbServerError> {
        self.commands.lock().await.push(command.to_owned());
        if !self.succeeds || !command.contains(" && echo ") {
            return Ok(String::new());
        }
        Ok(command.rsplit(' ').next().unwrap_or_default().to_owned())
    }
}

fn entry(key: DeviceRestoreKey, original: &impl serde::Serialize) -> DeviceRestoreEntry {
    DeviceRestoreEntry {
        key,
        original: serde_json::to_vec(original).expect("encodable"),
        lifetime: DeviceRestoreLifetime::Session,
        owner: DeviceRestoreProcess::owner().to_owned(),
        session_id: "s".to_owned(),
        recorded_at: OffsetDateTime::UNIX_EPOCH,
    }
}

#[test]
fn the_accessibility_key_round_trips_to_its_setting_and_no_other_key_reads_as_one() {
    let key = android_accessibility_key("textSize");
    assert_eq!(key.0, "android.accessibility.textSize");
    assert_eq!(android_accessibility_setting(&key), Some("textSize"));
    assert_eq!(android_accessibility_setting(&DeviceRestoreKey::CLIPBOARD_TEXT), None);
    assert_eq!(android_accessibility_setting(&DeviceRestoreKey::new("android.accessibility.")), None);
}

#[tokio::test]
async fn closing_would_undo_the_rotation_trail_turned_and_the_route_of_an_app_to_metro() {
    // The record of the routes is shared by the process: a serial no other test closes.
    const PHONE: &str = "phone-with-metro";
    let folder = tempfile::tempdir().expect("a folder");
    let journal = folder.path().join("rotation.json");
    let shell = DeviceShell::new();
    let connection = make_connection_with(&shell, |parts| {
        parts.rotation = Some(AndroidRotationJournal { file: journal.clone(), transport_id: "7".to_owned() });
        parts.application_provider = Arc::new(AndroidApplicationProvider::new("adb", PHONE, None, shell.clone()));
    });
    assert!(!connection.undoes_changes_of_its_own());

    std::fs::write(&journal, "{}").expect("written");
    assert!(connection.undoes_changes_of_its_own());
    std::fs::remove_file(&journal).expect("removed");
    assert!(!connection.undoes_changes_of_its_own());

    let routes = AndroidDevServerReverseLedger::shared();
    routes.record(8081, PHONE);
    assert!(connection.undoes_changes_of_its_own());
    routes.take(PHONE);
    assert!(!connection.undoes_changes_of_its_own());
}

#[tokio::test]
async fn a_clipboard_entry_writes_the_saved_text_back_through_the_runner() {
    let (connection, runner) = activated(&DeviceShell::new()).await;
    runner.write_clipboard("written by Trail".to_owned()).await.expect("written");
    let saved = AndroidClipboardRestore::new("what the person had");
    connection.restore(&entry(DeviceRestoreKey::CLIPBOARD_TEXT, &saved)).await.expect("restored");
    assert_eq!(runner.clipboard_text(), "what the person had");
}

#[tokio::test]
async fn a_clipboard_write_that_fails_is_an_error_so_the_entry_stays_in_the_ledger() {
    let (connection, runner) = activated(&DeviceShell::new()).await;
    runner.fail_clipboard_write(TrailError::new(TrailErrorCode::RunnerUnavailable, "gone"));
    let saved = AndroidClipboardRestore::new("x");
    assert!(connection.restore(&entry(DeviceRestoreKey::CLIPBOARD_TEXT, &saved)).await.is_err());
}

#[tokio::test]
async fn an_accessibility_entry_runs_its_saved_operations_as_one_line_and_checks_the_marker() {
    let shell = RecordingRestoreShell::new(true);
    let connection = make_connection_with(&DeviceShell::new(), |parts| parts.shell_runner = shell.clone());
    let setting = |name: &str, value: Option<&str>| AndroidSettingRestoreOperation::Setting {
        namespace: "global".to_owned(),
        name: name.to_owned(),
        value: value.map(str::to_owned),
    };
    let original = AndroidAccessibilityRestore::new(
        "reduceMotion",
        vec![
            setting("window_animation_scale", Some("1.0")),
            setting("transition_animation_scale", None),
            AndroidSettingRestoreOperation::WmDensity { density: None },
        ],
    );
    connection.restore(&entry(android_accessibility_key("reduceMotion"), &original)).await.expect("restored");
    assert_eq!(
        *shell.commands.lock().await,
        ["settings put global window_animation_scale '1.0' && \
          settings delete global transition_animation_scale && wm density reset && \
          echo trail-accessibility-restored"]
    );
}

#[tokio::test]
async fn an_accessibility_restore_the_device_did_not_confirm_is_an_error_so_the_entry_stays() {
    let shell = RecordingRestoreShell::new(false);
    let connection = make_connection_with(&DeviceShell::new(), |parts| parts.shell_runner = shell.clone());
    let original = AndroidAccessibilityRestore::new(
        "appearance",
        vec![AndroidSettingRestoreOperation::UiModeNight { mode: "no".to_owned() }],
    );
    assert!(connection.restore(&entry(android_accessibility_key("appearance"), &original)).await.is_err());
}
