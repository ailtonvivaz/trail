//! The topics of one device: the tools, how it is held, its applications and its screen reader. The
//! fake device has no tool provider, so a tool's reading is unavailable, never an ended topic.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use trail_base::TrailErrorCode;
use trail_device::{DeviceFoldChangeRequest, DeviceFoldState, DeviceFoldTarget, DevicePose};
use trail_runtime::{
    DevicePhysicalOrientation, DevicePosture, PerceptionRole, PlatformPerceptionNode, PlatformPerceptionObservation,
    PlatformScreenshot, ScreenGeometry, ScreenPixelSize, ScreenRect,
};
use trail_session::testing::{FakeFoldFixture, FakeOutputFixture};

use crate::observation_topics::support::{Daemon, owner};

const HOUR: Duration = Duration::from_secs(3_600);
const APPLICATION: (&str, &str) = ("applicationId", "com.example.app");
const SOURCE: (&str, &str) = ("sourceId", "Documents/a.sqlite");

fn assert_unavailable(reading: &Value, topic: &str) {
    assert_eq!(reading["state"], "unavailable", "{topic}: {reading}");
    assert_eq!(reading["error"]["code"], "capability_unavailable", "{topic}: {reading}");
}

#[tokio::test(start_paused = true)]
async fn a_tool_the_device_has_no_provider_for_is_one_unavailable_reading_and_the_topic_goes_on() {
    let daemon = Daemon::new();
    for key in [
        daemon.of_device_with("accessibilityTree", &[("detail", "full"), ("include", "keyboard,system"), APPLICATION]),
        daemon.of_device_with("performance", &[APPLICATION, ("processId", "42")]),
        daemon.of_device_with("accessibilitySettings", &[("mode", "fast")]),
        daemon.of_device("biometricEnrollment"),
        daemon.of_device_with("permissions", &[APPLICATION]),
        daemon.of_device("regional"),
        daemon.of_device("rotationLock"),
        daemon.of_device("fold"),
        daemon.of_device("screenReader"),
        daemon.of_device("screenReaderCursor"),
        daemon.of_device_with("appDataSources", &[APPLICATION]),
        daemon.of_device_with("appDataContent", &[APPLICATION, SOURCE]),
        daemon.of_device_with("appDataTable", &[APPLICATION, SOURCE, ("table", "t")]),
    ] {
        let topic = key.topic.clone();
        let mut readings = daemon.subscribe(key).await.unwrap();
        assert_unavailable(&readings.next().await, &topic);
        readings.assert_quiet(Duration::from_secs(120)).await;
    }
}

/// A topic, the parameters it is asked with, the message of the refusal and the field it names.
type Refusal = (&'static str, &'static [(&'static str, &'static str)], &'static str, &'static str);

#[tokio::test]
async fn a_key_the_topic_cannot_read_refuses_the_subscription_and_names_the_field() {
    let daemon = Daemon::new();
    let cases: &[Refusal] = &[
        (
            "performance",
            &[("processId", "first")],
            "The processId parameter of the performance topic must be an integer.",
            "params.processId",
        ),
        ("accessibilitySettings", &[("mode", "slow")], "Unknown accessibility settings mode.", "params.mode"),
        ("reactNative", &[], "The reactNative topic needs the applicationId parameter.", "params.applicationId"),
        ("permissions", &[], "The permissions topic needs an application.", "params.applicationId"),
        (
            "permissions",
            &[("applicationId", "")],
            "The permissions topic needs an application.",
            "params.applicationId",
        ),
        (
            "permissions",
            &[("applicationId", "not an id")],
            "The application identifier is not valid.",
            "params.applicationId",
        ),
        (
            "permissions",
            &[APPLICATION, ("intervalMs", "100")],
            "The topic does not take this parameter.",
            "params.intervalMs",
        ),
        ("perception", &[], "The perception topic needs an application.", "params.applicationId"),
        ("perception", &[APPLICATION, ("detail", "full")], "The topic does not take this parameter.", "params.detail"),
        (
            "perception",
            &[APPLICATION, ("intervalMs", "fast")],
            "The observation interval must be a whole number of milliseconds.",
            "params.intervalMs",
        ),
        ("accessibilityTree", &[("detail", "most")], "Unknown accessibility tree detail.", "params.detail"),
        ("accessibilityTree", &[("include", "keyboard,")], "Unknown accessibility tree layer.", "params.include"),
        ("accessibilityTree", &[("extra", "1")], "The topic does not take this parameter.", "params.extra"),
        ("screenReader", &[("extra", "1")], "The screenReader topic does not take parameters.", "params.extra"),
        (
            "screenReaderCursor",
            &[("extra", "1")],
            "The screenReaderCursor topic does not take parameters.",
            "params.extra",
        ),
        (
            "screenReaderSpeech",
            &[("extra", "1")],
            "The screenReaderSpeech topic does not take parameters.",
            "params.extra",
        ),
        ("screenGeometry", &[("extra", "1")], "The screenGeometry topic does not take parameters.", "params.extra"),
        ("appDataSources", &[], "The appDataSources topic needs the applicationId parameter.", "params.applicationId"),
        ("appDataSources", &[APPLICATION, SOURCE], "The appDataSources topic does not take sourceId.", "sourceId"),
        (
            "appDataTable",
            &[APPLICATION, SOURCE, ("table", "t"), ("offset", "x")],
            "The appDataTable offset must be an integer.",
            "offset",
        ),
    ];
    for (topic, parameters, message, field) in cases {
        let refused = daemon.refusal(daemon.of_device_with(topic, parameters)).await;
        assert_eq!(
            refused,
            (TrailErrorCode::InvalidArgument, (*message).to_owned(), Some((*field).to_owned())),
            "{topic} {parameters:?}"
        );
    }
    for topic in [
        "accessibilityTree",
        "fold",
        "rotationLock",
        "regional",
        "applications",
        "screenGeometry",
        "screenReaderSpeech",
    ] {
        let (code, message, field) = daemon.refusal(daemon.global(topic)).await;
        assert_eq!(code, TrailErrorCode::InvalidArgument, "{topic}");
        assert_eq!(message, format!("The {topic} topic needs a device."));
        assert_eq!(field.as_deref(), Some("deviceId"), "{topic}");
    }
}

fn fold(posture: DevicePosture) -> DeviceFoldState {
    DeviceFoldState::new(posture, None, 1, 2, None, DevicePose::ALL).unwrap()
}

#[tokio::test(start_paused = true)]
async fn fold_sends_the_state_and_again_when_it_changed_by_the_safety_read_at_the_latest() {
    let fixture = FakeFoldFixture::new(fold(DevicePosture::Folded), |request, _| {
        Ok(fold(request.target.expected_posture().expect("the test asks for a posture")))
    });
    let daemon = Daemon::with(None, Some(Arc::new(fixture)));
    let mut readings = daemon.subscribe(daemon.of_device("fold")).await.unwrap();
    let first = readings.next().await;
    assert_eq!((&first["state"], &first["data"]["state"]["posture"]), (&json!("available"), &json!("folded")));

    let sweep = DeviceFoldChangeRequest::DEFAULT_SWEEP_MILLISECONDS;
    let target = DeviceFoldTarget::Posture(DevicePosture::Unfolded);
    let unfold = DeviceFoldChangeRequest::new(target, None, sweep).unwrap();
    daemon.application.change_device_fold(&daemon.device_id, &owner(), unfold).await.unwrap();
    // This fake device signals nothing: the net finds the change.
    let started = tokio::time::Instant::now();
    assert_eq!(readings.next().await["data"]["state"]["posture"], "unfolded");
    assert!(started.elapsed() <= Duration::from_secs(31), "read again after {:?}", started.elapsed());
}

fn screen() -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, 402.0, 874.0).unwrap(),
        Some(ScreenPixelSize::new(1_206, 2_622).unwrap()),
        3.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap()
}

fn screenshot() -> PlatformScreenshot {
    let mut png = vec![137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13];
    png.extend(b"IHDR");
    png.extend(1_206_u32.to_be_bytes());
    png.extend(2_622_u32.to_be_bytes());
    PlatformScreenshot::new(png, screen(), "a".repeat(64)).unwrap()
}

/// An application whose only control is a button labelled `label`.
fn screen_with(label: &str) -> PlatformPerceptionObservation {
    let geometry = screen();
    let frame = geometry.viewport_in_screen_points;
    let root = PlatformPerceptionNode::new(0, None, PerceptionRole::Application, "Application", frame, true);
    let frame = ScreenRect::new(20.0, 40.0, 80.0, 44.0).unwrap();
    let mut button = PlatformPerceptionNode::new(1, Some(0), PerceptionRole::Button, "Button", frame, true);
    button.label = Some(label.to_owned());
    PlatformPerceptionObservation::new(APPLICATION.1, geometry, vec![root, button])
}

#[tokio::test(start_paused = true)]
async fn screen_geometry_is_read_again_after_a_turn_and_an_unchanged_screen_is_not_sent_again() {
    let daemon = Daemon::with(Some(FakeOutputFixture::new(screen(), screenshot(), HashMap::new())), None);
    let mut readings = daemon.subscribe(daemon.of_device("screenGeometry")).await.unwrap();
    let first = readings.next().await;
    assert_eq!(first["state"], "available", "{first}");
    assert_eq!(first["data"]["geometry"]["viewportInScreenPoints"]["width"], 402.0);

    // The turn fails on this device and signals all the same; the geometry read after it is the one
    // already sent, though it carries another capture time.
    let turned = DevicePhysicalOrientation::LandscapeLeft;
    daemon.application.change_device_orientation(&daemon.device_id, &owner(), turned).await.unwrap_err();
    readings.assert_quiet(HOUR).await;
}

#[tokio::test(start_paused = true)]
async fn perception_sends_the_screen_and_again_only_when_something_on_it_changed() {
    let perceptions = HashMap::from([(APPLICATION.1.to_owned(), screen_with("Continue"))]);
    let daemon = Daemon::with(Some(FakeOutputFixture::new(screen(), screenshot(), perceptions)), None);
    let mut readings = daemon.subscribe(daemon.of_device_with("perception", &[APPLICATION])).await.unwrap();
    let label = |reading: &Value| reading["data"]["elements"][1]["label"].clone();
    let first = readings.next().await;
    assert_eq!((&first["state"], label(&first)), (&json!("available"), json!("Continue")), "{first}");
    // Every read has its own snapshot id and capture time; the screen is the same.
    readings.assert_quiet(HOUR).await;

    daemon.adapter.set_perception_sequence(vec![screen_with("Done")], APPLICATION.1);
    let second = readings.next().await;
    assert_eq!(label(&second), "Done", "{second}");
    assert_ne!(first["data"]["snapshotId"], second["data"]["snapshotId"]);
}

#[tokio::test(start_paused = true)]
async fn the_screen_gate_is_one_value_with_a_reading_of_each_thing_in_the_way() {
    let daemon = Daemon::new();
    let mut readings = daemon.subscribe(daemon.of_device("screenGate")).await.unwrap();
    let first = readings.next().await;
    let gate = first.as_object().unwrap_or_else(|| panic!("the parts: {first}"));
    assert_eq!(gate.keys().collect::<Vec<_>>(), ["biometricPrompt", "deviceLock", "protectedScreen"]);
    assert_unavailable(&gate["biometricPrompt"], "biometricPrompt");
    assert_eq!(gate["deviceLock"]["state"], "available", "{first}");
    assert_eq!(gate["deviceLock"]["data"]["released"], true, "{first}");
    // Each read is a new probe with its own lease; none of that is a change of the gate.
    readings.assert_quiet(HOUR).await;
}

#[tokio::test(start_paused = true)]
async fn applications_and_react_native_answer_what_the_device_and_its_metro_say() {
    let daemon = Daemon::new();
    let mut applications = daemon.subscribe(daemon.of_device("applications")).await.unwrap();
    let first = applications.next().await;
    assert_eq!(first["state"], "unavailable", "the fake device lists no application: {first}");
    let mut status = daemon.subscribe(daemon.of_device_with("reactNative", &[APPLICATION])).await.unwrap();
    let first = status.next().await;
    assert_eq!(first["state"], "unavailable", "{first}");
}

#[tokio::test]
async fn speech_sends_nothing_until_the_reader_says_something() {
    let daemon = Daemon::new();
    let mut phrases = daemon.subscribe(daemon.of_device("screenReaderSpeech")).await.unwrap();
    phrases.assert_quiet(Duration::from_millis(100)).await;
}

/// The fake phone has no regional provider, so each reading is a failure; its code tells how far it
/// got.
#[tokio::test(start_paused = true)]
async fn a_topic_opens_nothing_on_a_phone_nobody_uses_and_reads_again_once_a_command_opened_it() {
    let daemon = Daemon::with_phone();
    let mut regional = daemon.subscribe(daemon.of_device("regional")).await.unwrap();
    assert!(regional.next().await.to_string().contains("not_in_use"));
    assert_eq!(daemon.adapter.create_count(), 0);

    let _hold = daemon.application.open_session_hold("connection", &daemon.device_id, &owner()).await.unwrap();

    regional.next_where(|value| !value.to_string().contains("not_in_use")).await;
    assert_eq!(daemon.adapter.create_count(), 1);
}
