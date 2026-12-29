//! The connector under the real Session runtime, on both platforms.

use crate::support::{ANDROID_ALERT_SOURCE, APP, FakeAppium, Fixture, IOS_ALERT_SOURCE, Reply};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;
use trail_base::{ContinuousRuntimeClock, DeviceEnvironment, DevicePlatform, TrailErrorCode, TrailResult};
use trail_runtime::{
    ApplicationTarget, ElementInputAction, ElementQuery, ElementQueryFields, ElementWaitCondition, ElementWaitUntil,
    InputAction, InputActionRequest, InputCompletionPolicy, InputCompletionPolicyFields, InputDuration,
    NormalizedPoint, PerceptionSnapshot, PhysicalInputAction, SessionClientKind, SessionOwnerRequest,
    SynchronizationMode, SynchronizationTerminal, SynchronizationWaitRequest,
};
use trail_session::{
    ActionPlan, ActionPlanExecutor, ActionPlanResultVerdict, ActionPlanStep, ActionPlanStepCall, RuntimeCoordinator,
    RuntimeCoordinatorConfiguration, SessionHandle,
};

pub fn owner(name: &str) -> SessionOwnerRequest {
    SessionOwnerRequest::new(SessionClientKind::Test, name, "appium.test", name, None).unwrap()
}

async fn started(fake: &FakeAppium, platform: DevicePlatform) -> (Fixture, Arc<RuntimeCoordinator>, SessionHandle) {
    let fixture = Fixture::new(fake, platform);
    let host = fixture.host(Arc::new(ContinuousRuntimeClock));
    let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new("daemon", host.adapters())).unwrap();
    runtime.start_power_watch(host.changes());
    runtime.start_device(&fixture.device.device_id, false).await.unwrap();
    let session = runtime.open_session(&fixture.device.device_id, &owner("flow")).await.unwrap();
    (fixture, runtime, session)
}

fn query(identifier: &str) -> ElementQuery {
    ElementQuery::new(ElementQueryFields {
        accessibility_identifier: Some(identifier.to_owned()),
        ..ElementQueryFields::default()
    })
    .unwrap()
}

fn input(number: u32, action: InputAction) -> InputActionRequest {
    InputActionRequest::new(
        format!("00000000-0000-0000-0000-{number:012}"),
        action,
        InputCompletionPolicy::dispatch(),
        false,
        None,
        false,
    )
    .unwrap()
}

fn element(action: ElementInputAction) -> InputAction {
    InputAction::Element(Box::new(action))
}

fn tap(identifier: &str) -> InputAction {
    element(ElementInputAction::Tap { application: ApplicationTarget::Foreground, query: query(identifier) })
}

fn swipe_up() -> InputAction {
    InputAction::Physical(PhysicalInputAction::Swipe {
        from: NormalizedPoint::new(0.5, 0.8).unwrap(),
        to: NormalizedPoint::new(0.5, 0.2).unwrap(),
        duration: InputDuration::new(300).unwrap(),
    })
}

fn appears(identifier: &str) -> SynchronizationWaitRequest {
    let condition = ElementWaitCondition::new(query(identifier), ElementWaitUntil::Appears, None).unwrap();
    let policy = InputCompletionPolicy::new(InputCompletionPolicyFields::mode(SynchronizationMode::Element)).unwrap();
    SynchronizationWaitRequest::new(None, policy, None, None, Some(condition)).unwrap()
}

fn identifiers(snapshot: &PerceptionSnapshot) -> Vec<&str> {
    snapshot.elements.iter().filter_map(|e| e.accessibility_identifier.as_deref()).collect()
}

/// The points of every finger that touched down, in the order they were sent.
fn touched(fake: &FakeAppium) -> Vec<(f64, f64)> {
    fake.requests()
        .iter()
        .filter(|request| request.path.ends_with("/actions"))
        .filter_map(|request| {
            let first = &request.body["actions"][0]["actions"][0];
            first["x"].as_f64().zip(first["y"].as_f64())
        })
        .collect()
}

async fn open_read_tap_fill_scroll_wait_and_end(platform: DevicePlatform, field: &str, button: &str) {
    let ios = platform == DevicePlatform::Ios;
    let fake = FakeAppium::start(ios).await;
    // Where the field is, in the driver's units.
    fake.behavior.lock().unwrap().focused = if ios { (20.0, 100.0, 350.0, 44.0) } else { (53.0, 263.0, 975.0, 116.0) };
    let (fixture, runtime, session) = started(&fake, platform).await;
    let access = session.access();

    let snapshot = access.capture_perception_snapshot(None).await.unwrap();
    assert_eq!(snapshot.application_id, APP);
    assert!(identifiers(&snapshot).contains(&field), "{:?}", identifiers(&snapshot));
    assert!(!identifiers(&snapshot).contains(&"hidden"));
    assert_eq!(identifiers(&snapshot).contains(&"unseen-button"), ios);
    let named = snapshot.elements.iter().find(|e| e.accessibility_identifier.as_deref() == Some(field)).unwrap();
    assert_eq!((named.value.as_deref(), named.placeholder.as_deref()), (None, Some("Your name")));

    access.perform_input(input(1, tap(button))).await.unwrap();
    let fill = element(ElementInputAction::Fill {
        application: ApplicationTarget::Foreground,
        query: query(field),
        text: "Grace".to_owned(),
    });
    access.perform_input(input(2, fill)).await.unwrap();
    access.perform_input(input(3, swipe_up())).await.unwrap();
    let waited = access.wait_for_synchronization(&appears(button)).await.unwrap();
    assert_eq!(waited.terminal, SynchronizationTerminal::Satisfied);

    let expected = if ios {
        vec![(195.0, 222.0), (195.0, 122.0), (195.0, 675.0)]
    } else {
        vec![(541.0, 583.0), (541.0, 321.0), (540.0, 1920.0)]
    };
    assert_eq!(touched(&fake), expected);
    assert_eq!(fake.count("POST", "/element/field-1/clear"), 1);
    let written: Vec<_> = fake
        .requests()
        .into_iter()
        .filter(|request| request.path.ends_with("/element/field-1/value"))
        .map(|request| request.body["text"].clone())
        .collect();
    assert_eq!(written, ["Grace"]);

    session.close();
    assert_eq!(fake.count("DELETE", "/session/session-1"), 0);
    runtime.stop_device(&fixture.device.device_id).await.unwrap();
    assert_eq!(fake.count("DELETE", "/session/session-1"), 1);
    assert_eq!(fake.count("POST", "/session"), 1);
}

#[tokio::test]
async fn an_ios_device_is_opened_read_typed_into_scrolled_and_ended() {
    open_read_tap_fill_scroll_wait_and_end(DevicePlatform::Ios, "name-field", "continue-button").await;
}

#[tokio::test]
async fn an_android_device_is_opened_read_typed_into_scrolled_and_ended() {
    open_read_tap_fill_scroll_wait_and_end(
        DevicePlatform::Android,
        "com.example.app:id/name",
        "com.example.app:id/continue",
    )
    .await;
}

async fn system_alert_is_read_with_its_owner_and_tapped(platform: DevicePlatform, button: &str, owner_id: &str) {
    let ios = platform == DevicePlatform::Ios;
    let fake = FakeAppium::start(ios).await;
    {
        let mut behavior = fake.behavior.lock().unwrap();
        behavior.source = if ios { IOS_ALERT_SOURCE } else { ANDROID_ALERT_SOURCE }.to_owned();
        behavior.front = owner_id.to_owned();
        behavior.alert = true;
    }
    let (_fixture, _runtime, session) = started(&fake, platform).await;
    let access = session.access();
    let request = trail_runtime::PerceptionRequest::new(APP).unwrap();

    let snapshot = access.capture_perception_snapshot(Some(request)).await.unwrap();
    assert!(
        identifiers(&snapshot).contains(&button)
            || snapshot.elements.iter().any(|e| e.label.as_deref() == Some(button))
    );
    assert!(snapshot.elements.iter().any(|e| e.system_owner.as_deref() == Some(owner_id)));

    let allow = Some("Allow".to_owned());
    let (label, value) = if ios { (allow, None) } else { (None, allow) };
    let query = ElementQuery::new(ElementQueryFields { label, value, ..ElementQueryFields::default() }).unwrap();
    let tap = element(ElementInputAction::Tap { application: ApplicationTarget::Identifier(APP.to_owned()), query });
    access.perform_input(input(1, tap)).await.unwrap();
    assert_eq!(touched(&fake).len(), 1);
}

#[tokio::test]
async fn an_ios_system_alert_shows_its_owner_and_takes_a_tap() {
    system_alert_is_read_with_its_owner_and_tapped(DevicePlatform::Ios, "Allow", "com.apple.springboard").await;
}

#[tokio::test]
async fn an_android_system_dialog_shows_its_owner_and_takes_a_tap() {
    system_alert_is_read_with_its_owner_and_tapped(
        DevicePlatform::Android,
        "com.android.permissioncontroller:id/permission_allow_button",
        "com.google.android.permissioncontroller",
    )
    .await;
}

#[tokio::test]
async fn a_tap_whose_answer_is_lost_reaches_the_server_once() {
    let fake = FakeAppium::start(true).await;
    fake.answer("POST", "/actions", |_| Some(Reply::Hangup));
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Ios).await;

    let error = session.access().perform_input(input(1, tap("continue-button"))).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(fake.count("POST", "/actions"), 1);
    session.access().capture_screenshot().await.unwrap();
}

#[tokio::test]
async fn a_command_cancelled_halfway_keeps_the_session_for_the_next_one() {
    let fake = FakeAppium::start(true).await;
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Ios).await;
    let silent = std::sync::atomic::AtomicBool::new(true);
    fake.answer("GET", "/screenshot", move |_| {
        silent.swap(false, std::sync::atomic::Ordering::SeqCst).then_some(Reply::Silence)
    });

    tokio::select! {
        captured = session.access().capture_screenshot() => panic!("answered: {}", captured.is_ok()),
        () = fake.wait_for("GET", "/screenshot", 1) => {}
    }
    session.access().capture_screenshot().await.unwrap();

    assert_eq!(fake.count("POST", "/session"), 1);
    assert_eq!(fake.count("DELETE", "/session/session-1"), 0);
}

#[tokio::test]
async fn a_server_without_a_command_is_asked_the_older_way_once_it_said_so() {
    let fake = FakeAppium::start(false).await;
    fake.answer("POST", "/execute/sync", |request| {
        (request.body["script"] == "mobile: pressKey")
            .then(|| Reply::Error(404, "unknown command", "no pressKey".into()))
    });
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Android).await;
    let home = InputAction::Physical(PhysicalInputAction::Home);

    session.access().perform_input(input(1, home.clone())).await.unwrap();
    session.access().perform_input(input(2, home)).await.unwrap();

    let scripts = fake.requests().iter().filter(|r| r.body["script"] == "mobile: pressKey").count();
    assert_eq!((scripts, fake.count("POST", "/appium/device/press_keycode")), (1, 2));
}

#[tokio::test]
async fn a_session_the_server_ended_stops_the_device_and_says_why() {
    let fake = FakeAppium::start(true).await;
    let (fixture, runtime, session) = started(&fake, DevicePlatform::Ios).await;
    fake.answer("GET", "/screenshot", |_| Some(Reply::Error(404, "invalid session id", "gone".into())));

    let error = session.access().capture_screenshot().await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.message.contains("The server ended the session"), "{}", error.message);
    let devices = runtime.discover_devices().await.devices;
    let device = devices.iter().find(|d| d.device_id == fixture.device.device_id).unwrap();
    assert!(device.diagnostic.as_ref().is_some_and(|d| d.message.contains("The server ended the session")));
    assert_eq!(fake.count("POST", "/session"), 1);
}

/// A server from before the `mobile:` commands, which only has the routes Appium 3 dropped.
#[tokio::test]
async fn an_old_server_is_driven_by_its_old_routes() {
    let fake = FakeAppium::start(false).await;
    fake.answer("POST", "/execute/sync", |_| Some(Reply::Error(404, "unknown command", "no mobile".into())));
    fake.answer("GET", "/appium/device/current_package", |_| Some(Reply::Value(APP.into())));
    fake.answer("GET", "/appium/device/display_density", |_| Some(Reply::Value(420.into())));
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Android).await;

    let snapshot = session.access().capture_perception_snapshot(None).await.unwrap();
    session.access().perform_input(input(1, InputAction::Physical(PhysicalInputAction::Home))).await.unwrap();

    assert_eq!(snapshot.application_id, APP);
    assert_eq!(fake.count("POST", "/appium/device/press_keycode"), 1);
}

#[tokio::test]
async fn a_tap_a_gateway_lost_has_an_unknown_outcome() {
    let fake = FakeAppium::start(true).await;
    fake.answer("POST", "/actions", |_| Some(Reply::Gateway(504)));
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Ios).await;

    let error = session.access().perform_input(input(1, tap("continue-button"))).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(fake.count("POST", "/actions"), 1);
}

#[tokio::test]
async fn a_plan_with_no_known_app_and_no_picture_waits_on_the_screen_in_front() {
    let fake = FakeAppium::start(false).await;
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Android).await;
    let swipe = InputAction::Physical(PhysicalInputAction::Swipe {
        from: NormalizedPoint::new(0.5, 0.8).unwrap(),
        to: NormalizedPoint::new(0.5, 0.2).unwrap(),
        duration: InputDuration::new(100).unwrap(),
    });
    let step = ActionPlanStep::new(
        0,
        "swipe",
        "swipe up",
        ActionPlanStepCall::Input {
            action: swipe,
            completion: None,
            scroll_into_view: false,
            expect_screen_reader: None,
        },
    );
    let executor = ActionPlanExecutor::new(Arc::new(session.access().clone()), Arc::new(ContinuousRuntimeClock));

    let result = executor.run(&ActionPlan::new(vec![step]), &CancellationToken::new(), |_| async {}).await;

    assert_eq!(result.verdict, ActionPlanResultVerdict::Passed, "{:?}", result.steps);
    let synchronization = result.synchronization.expect("the screen after the plan");
    assert!(synchronization.terminal_snapshot.is_some());
}

#[tokio::test]
async fn a_command_running_when_the_session_ends_fails_with_the_same_reason() {
    let fake = FakeAppium::start(true).await;
    let (_fixture, runtime, session) = started(&fake, DevicePlatform::Ios).await;
    fake.answer("GET", "/screenshot", |_| Some(Reply::Silence));
    fake.answer("GET", "/source", |_| Some(Reply::Error(404, "invalid session id", "gone".into())));
    let access = session.access().clone();
    let running = tokio::spawn(async move { access.capture_screenshot().await });
    fake.wait_for("GET", "/screenshot", 1).await;

    let _ = session.access().capture_perception_snapshot(None).await;
    runtime.retire_sessions_of_stopped_devices().await;
    let error = running.await.unwrap().unwrap_err();

    assert!(error.message.contains("The server ended the session"), "{}", error.message);
}

#[tokio::test]
async fn erasing_data_asks_for_a_phone_driven_by_a_server_on_this_computer() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Android);
    let mut own = crate::support::new_device("Grace", DevicePlatform::Android);
    own.environment = DeviceEnvironment::Physical;
    let phone = fixture.registry.add_device(own).unwrap();
    let host = fixture.host(Arc::new(ContinuousRuntimeClock));
    let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new("daemon", host.adapters())).unwrap();
    runtime.start_power_watch(host.changes());
    runtime.start_device(&phone.device_id, false).await.unwrap();
    let session = runtime.open_session(&phone.device_id, &owner("flow")).await.unwrap();

    let listed = runtime.discover_devices().await.devices;
    assert!(listed.iter().any(|device| device.device_id == phone.device_id && device.is_persons_own()));
    let error = session.access().clear_application_data(Some(APP)).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(fake.requests().iter().filter(|r| r.body["script"] == "mobile: clearApp").count(), 0);
}

/// The driver wraps a form in a table and a cell, which the simulator's own tree does not have.
#[tokio::test]
async fn a_field_inside_an_ios_form_takes_text() {
    let fake = FakeAppium::start(true).await;
    {
        let mut behavior = fake.behavior.lock().unwrap();
        let field = behavior.source.find("<XCUIElementTypeTextField").unwrap();
        behavior.source.insert_str(field, r#"<XCUIElementTypeCollectionView type="XCUIElementTypeCollectionView" enabled="true" visible="true" x="0" y="0" width="390" height="844"><XCUIElementTypeCell type="XCUIElementTypeCell" enabled="true" visible="true" x="0" y="90" width="390" height="64">"#);
        let end = field + behavior.source[field..].find("/>").unwrap() + 2;
        behavior.source.insert_str(end, "</XCUIElementTypeCell></XCUIElementTypeCollectionView>");
        behavior.focused = (20.0, 100.0, 350.0, 44.0);
    }
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Ios).await;
    let fill = element(ElementInputAction::Fill {
        application: ApplicationTarget::Foreground,
        query: query("name-field"),
        text: "Grace".to_owned(),
    });

    session.access().perform_input(input(1, fill)).await.unwrap();

    assert_eq!(fake.count("POST", "/element/field-1/value"), 1);
}

/// Fills the name field of a fake that shows `shown` after each write; the writes it took.
async fn writes_until_shown(text: &str, shown: &[&'static str]) -> (TrailResult<()>, usize) {
    let fake = FakeAppium::start(true).await;
    {
        let mut behavior = fake.behavior.lock().unwrap();
        behavior.shown = shown.iter().copied().collect();
        behavior.focused = (20.0, 100.0, 350.0, 44.0);
    }
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Ios).await;
    let fill = element(ElementInputAction::Fill {
        application: ApplicationTarget::Foreground,
        query: query("name-field"),
        text: text.to_owned(),
    });
    let result = session.access().perform_input(input(1, fill)).await.map(drop);
    (result, fake.count("POST", "/element/field-1/value"))
}

#[tokio::test]
async fn a_fill_that_lost_letters_is_written_again() {
    let (result, writes) = writes_until_shown("Grace-01", &["Gr-01"]).await;
    result.unwrap();
    assert_eq!(writes, 2);
}

#[tokio::test]
async fn a_fill_that_keeps_losing_letters_fails() {
    let (result, writes) = writes_until_shown("Grace-01", &["Gr-01", "Grac01", "G01"]).await;
    assert_eq!(result.unwrap_err().code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(writes, 3);
}

#[tokio::test]
async fn a_text_the_app_changes_by_its_own_rule_is_accepted() {
    let (cut, writes) = writes_until_shown("Grace-01", &["Grace", "Grace"]).await;
    cut.unwrap();
    assert_eq!(writes, 2);
    let (secure, writes) = writes_until_shown("Grace-01", &["••••••••"]).await;
    secure.unwrap();
    assert_eq!(writes, 1);
}

#[tokio::test]
async fn a_fill_that_may_have_submitted_is_written_once() {
    for (text, shown) in [("Grace-01", ""), ("Grace\n", "Grac")] {
        let (result, writes) = writes_until_shown(text, &[shown]).await;
        result.unwrap();
        assert_eq!(writes, 1, "{text:?}");
    }
}

/// The windows of a phone with the keyboard up, topmost first, over the button of the app.
fn with_keyboard(source: &str) -> String {
    source.replace(
        r#"width="1080" height="2400">"#,
        r#"width="1080" height="2400">
  <android.widget.FrameLayout class="android.widget.FrameLayout" package="com.android.systemui" enabled="true" bounds="[0,0][1080,137]"/>
  <android.widget.FrameLayout class="android.widget.FrameLayout" package="com.example.keyboard" enabled="true" bounds="[0,500][1080,2400]">
    <android.widget.FrameLayout class="android.widget.FrameLayout" package="com.example.keyboard" resource-id="android:id/inputArea" enabled="true" bounds="[0,500][1080,2400]">
      <android.widget.TextView class="android.widget.TextView" package="com.example.keyboard" content-desc="q" enabled="true" bounds="[0,600][100,700]"/>
    </android.widget.FrameLayout>
  </android.widget.FrameLayout>"#,
    )
}

#[tokio::test]
async fn a_button_behind_the_android_keyboard_is_not_touched() {
    let fake = FakeAppium::start(false).await;
    {
        let mut behavior = fake.behavior.lock().unwrap();
        behavior.source = with_keyboard(&behavior.source);
    }
    let (_fixture, _runtime, session) = started(&fake, DevicePlatform::Android).await;
    let access = session.access();

    let snapshot = access.capture_perception_snapshot(None).await.unwrap();
    let error = access.perform_input(input(1, tap("com.example.app:id/continue"))).await.unwrap_err();

    assert_eq!(snapshot.keyboard_visible, Some(true));
    assert!(identifiers(&snapshot).contains(&"com.example.app:id/continue"));
    assert!(snapshot.elements.iter().all(|element| element.label.as_deref() != Some("q")));
    assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
    assert_eq!(touched(&fake), []);
}
