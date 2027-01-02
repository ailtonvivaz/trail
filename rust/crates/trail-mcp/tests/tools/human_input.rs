//! The person in the loop: confirmations and the choice of a device.

use std::sync::{Arc, Mutex};

use serde_json::{Value, json};
use trail_base::TrailErrorDetail;
use trail_client::{TrailCallConfirmation, TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    CaptureDeleteResult, ClipboardWriteResult, DeviceDeleteReceipt, DeviceForgetReceipt, DeviceList,
    DevicePrepareReceipt, DeviceTakeOverReceipt, DeviceUseReceipt, DeviceUseReleaseReceipt, LocationMutationResult,
};
use trail_mcp::human_input::ADB_SERVER_RESTART_WARNING;

use crate::tools::daemon::{FakeDaemon, Handlers, Person, Server, metadata, model, tool};

#[derive(Debug, Default)]
struct Recorded {
    deleted: Vec<Vec<String>>,
    waited_on: Vec<String>,
    writes: Vec<bool>,
    confirmed_effect: bool,
    questions: Vec<String>,
    adb_restarts: u32,
    prepared: Vec<String>,
    forgotten: Vec<String>,
    released: Vec<String>,
    used: Vec<String>,
    devices_deleted: Vec<String>,
    taken_over: Vec<String>,
}

impl Recorded {
    /// What the daemon does for a physical device: refuses an unconfirmed write until one confirmed
    /// call registered the effect for the Session. Returns whether it refuses.
    fn write(&mut self, asks: bool) -> bool {
        let confirmed = TrailCallConfirmation::is_confirmed();
        self.writes.push(confirmed);
        self.confirmed_effect |= confirmed;
        asks && !self.confirmed_effect
    }
}

#[derive(Clone, Default)]
struct Recorder(Arc<Mutex<Recorded>>);

impl Recorder {
    fn read<T>(&self, read: impl FnOnce(&mut Recorded) -> T) -> T {
        read(&mut self.0.lock().unwrap())
    }
}

const CLIPBOARD_SUMMARY: &str = "Writes the device clipboard.";
const LOCATION_SUMMARY: &str = "Simulates the device location.";

fn refusal(effect: &str, summary: &str) -> TrailClientError {
    let mut error = TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, "Confirmation is required.");
    error.details = vec![
        TrailErrorDetail::new("effect", effect),
        TrailErrorDetail::new("scope", "session"),
        TrailErrorDetail::new("summary", summary),
    ];
    error
}

fn descriptor(id: &str) -> Value {
    json!({
        "deviceId": id,
        "reference": format!("ref-{id}"),
        "platform": "ios",
        "environment": "simulator",
        "name": format!("Phone {id}"),
        "runtime": "iOS",
        "observedState": "started",
        "sessionReadiness": "ready",
        "known": false,
        "observedMonotonicNanoseconds": 1,
    })
}

/// The daemon of these tests; `asks` makes a clipboard or location write need confirmation.
fn daemon(recorder: &Recorder, devices: &'static [&'static str], asks: bool) -> Arc<FakeDaemon> {
    let r = || recorder.clone();
    let device_count = devices.len();
    FakeDaemon::new(Handlers {
        validate_scenario: Some(Box::new(|()| {
            Ok(model(json!({
                "valid": true,
                "diagnostics": [],
                "summary": { "name": "Example", "app": "com.example.app", "steps": 1, "variables": [] },
            })))
        })),
        start_scenario_run: Some(Box::new({
            let recorder = r();
            move |(device, source): (String, String)| {
                let refused = recorder.read(|state| {
                    state.questions.push(source);
                    state.used.push(device);
                    state.write(true)
                });
                if !refused {
                    return Ok(model(json!({ "diagnostics": [] })));
                }
                let mut error =
                    TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, "Confirm data erasure.");
                error.details = vec![
                    TrailErrorDetail::new("deviceId", "ios-simulator:one"),
                    TrailErrorDetail::new("scope", "everyCall"),
                ];
                Err(error)
            }
        })),
        delete_captures: Some(Box::new({
            let recorder = r();
            move |ids: Vec<String>| {
                recorder.read(|state| state.deleted.push(ids.clone()));
                Ok(CaptureDeleteResult { deleted: ids, metadata: model(metadata()) })
            }
        })),
        restart_adb_server: Some(Box::new({
            let recorder = r();
            move |()| {
                recorder.read(|state| state.adb_restarts += 1);
                Ok(())
            }
        })),
        prepare_device: Some(Box::new({
            let recorder = r();
            move |id: String| {
                recorder.read(|state| state.prepared.push(id.clone()));
                Ok(DevicePrepareReceipt { device_id: id, metadata: model(metadata()) })
            }
        })),
        forget_device: Some(Box::new({
            let recorder = r();
            move |id: String| {
                recorder.read(|state| state.forgotten.push(id.clone()));
                Ok(DeviceForgetReceipt { device_id: id, metadata: model(metadata()) })
            }
        })),
        delete_device: Some(Box::new({
            let recorder = r();
            move |id: String| {
                recorder.read(|state| state.devices_deleted.push(id.clone()));
                Ok(DeviceDeleteReceipt { device_id: id, metadata: model(metadata()) })
            }
        })),
        use_device: Some(Box::new({
            let recorder = r();
            move |id: String| {
                recorder.read(|state| state.used.push(id.clone()));
                let usage = json!({ "state": "inUse", "requested": true, "activeOperations": 0, "clients": [] });
                Ok(model::<DeviceUseReceipt>(json!({ "deviceID": id, "usage": usage, "metadata": metadata() })))
            }
        })),
        release_device: Some(Box::new({
            let recorder = r();
            move |id: String| {
                recorder.read(|state| state.released.push(id.clone()));
                Ok(DeviceUseReleaseReceipt { device_id: id, released: true, metadata: model(metadata()) })
            }
        })),
        take_over_device: Some(Box::new({
            let recorder = r();
            move |id: String| {
                recorder.read(|state| state.taken_over.push(id.clone()));
                Ok(DeviceTakeOverReceipt { device_id: id, previous_holder: None, metadata: model(metadata()) })
            }
        })),
        devices: Some(Box::new(move |()| {
            Ok(model::<DeviceList>(json!({
                "devices": devices.iter().map(|id| descriptor(id)).collect::<Vec<_>>(),
                "diagnostics": [],
                "notConfigured": [],
                "configurationRequired": false,
                "metadata": metadata(),
            })))
        })),
        write_clipboard: Some(Box::new({
            let recorder = r();
            move |()| {
                if recorder.read(|state| state.write(asks)) {
                    return Err(refusal("clipboard.write", CLIPBOARD_SUMMARY));
                }
                Ok(model::<ClipboardWriteResult>(json!({
                    "deviceID": "@started",
                    "sessionID": "session-human",
                    "generation": 1,
                    "byteCount": 5,
                    "metadata": metadata(),
                })))
            }
        })),
        set_location: Some(Box::new({
            let recorder = r();
            move |(device, latitude, longitude): (String, f64, f64)| {
                if recorder.read(|state| state.write(asks)) {
                    return Err(refusal("location.simulate", LOCATION_SUMMARY));
                }
                Ok(model::<LocationMutationResult>(json!({
                    "deviceID": device,
                    "sessionID": "session-human",
                    "generation": 1,
                    "mutation": "set",
                    "coordinates": { "latitude": latitude, "longitude": longitude },
                    "metadata": metadata(),
                })))
            }
        })),
        wait_for_synchronization: Some(Box::new({
            let recorder = r();
            move |request: crate::tools::daemon::WaitRequest| {
                let device = request.device_id;
                recorder.read(|state| state.waited_on.push(device.clone()));
                if device == "@started" && device_count > 1 {
                    let error = TrailClientError::new(TrailClientErrorCode::DeviceAmbiguous, "More than one device.");
                    return Err(error.detail("candidate", "ios:one").detail("candidate", "ios:two"));
                }
                Err(TrailClientError::new(TrailClientErrorCode::Timeout, "The screen did not settle."))
            }
        })),
        ..Handlers::default()
    })
}

const ONE: &[&str] = &["ios:one"];
/// All started; the daemon names the first two when it cannot choose.
const SEVERAL: &[&str] = &["ios:one", "ios:two", "ios:idle"];

async fn unattended(recorder: &Recorder, asks: bool) -> Server {
    Server::start(daemon(recorder, ONE, asks), None).await
}

/// A person who answers every question with `answer`, noting what they were asked.
fn answering(recorder: &Recorder, answer: Value) -> Person {
    let recorder = recorder.clone();
    Box::new(move |params| {
        let message = params["message"].as_str().unwrap().to_owned();
        recorder.read(|state| state.questions.push(message));
        json!({ "action": "accept", "content": answer })
    })
}

#[test]
fn only_the_tools_that_need_a_yes_take_confirm() {
    for tool in trail_mcp::catalog::current() {
        let takes = tool.input_schema.to_string().contains("\"confirm\"");
        assert_eq!(takes, trail_mcp::confirmation::takes_confirm_argument(&tool.name), "{}", tool.name);
    }
}

#[tokio::test]
async fn without_elicitation_an_irreversible_call_waits_for_confirm() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, false).await;
    let refused = server.call("delete_capture", json!({ "captureIds": ["cap-1"] })).await;
    assert!(refused.is_error());
    assert!(refused.text().contains(r#""code":"confirmation_required""#), "{}", refused.text());
    assert!(refused.text().contains("Delete Capture cap-1 from the gallery"), "{}", refused.text());
    assert!(recorder.read(|state| state.deleted.is_empty()));

    let done = server.call("delete_capture", json!({ "captureIds": ["cap-1"], "confirm": true })).await;
    assert!(!done.is_error(), "{}", done.text());
    assert_eq!(recorder.read(|state| state.deleted.clone()), [["cap-1"]]);
}

/// The tool is destructive and runs nothing until `confirm: true`; returns the confirmed output.
async fn destructive_until_confirmed(
    server: &mut Server,
    name: &str,
    device: &str,
    words: &str,
    ran: impl Fn() -> Vec<String>,
) -> Value {
    let annotations = tool(name).annotations;
    assert!(annotations.destructive_hint && !annotations.read_only_hint, "{name}");
    let refused = server.call(name, json!({ "deviceId": device })).await;
    assert!(refused.is_error(), "{name}");
    assert!(refused.text().contains(r#""code":"confirmation_required""#), "{}", refused.text());
    assert!(refused.text().contains(words), "{}", refused.text());
    assert_eq!(ran(), Vec::<String>::new());
    let done = server.call(name, json!({ "deviceId": device, "confirm": true })).await;
    assert_eq!(ran(), [device]);
    done.output().clone()
}

#[tokio::test]
async fn prepare_device_prepares_nothing_until_confirmed() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, false).await;
    let output = destructive_until_confirmed(
        &mut server,
        "prepare_device",
        "ios-device:0001",
        "Prepare ios-device:0001",
        || recorder.read(|state| state.prepared.clone()),
    )
    .await;
    assert_eq!(output["deviceID"], "ios-device:0001");
}

#[tokio::test]
async fn prepare_device_asks_before_reconnecting_and_respects_a_decline() {
    for answer in [true, false] {
        let recorder = Recorder::default();
        let person = answering(&recorder, json!({ "confirm": answer }));
        let mut server = Server::eliciting(daemon(&recorder, ONE, false), person).await;
        server.call("prepare_device", json!({ "deviceId": "ios-device:0001" })).await;
        recorder.read(|state| {
            assert!(state.questions[0].contains("Prepare ios-device:0001 with Xcode"));
            assert_eq!(state.prepared.len(), usize::from(answer));
        });
    }
}

#[tokio::test]
async fn forget_device_forgets_nothing_until_confirmed() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, false).await;
    let output =
        destructive_until_confirmed(&mut server, "forget_device", "ios-device:0001", "Forget ios-device:0001", || {
            recorder.read(|state| state.forgotten.clone())
        })
        .await;
    assert_eq!(output["deviceID"], "ios-device:0001");
}

#[tokio::test]
async fn delete_device_deletes_nothing_until_confirmed() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, false).await;
    let output = destructive_until_confirmed(
        &mut server,
        "delete_device",
        "ios-simulator:SIM-1",
        "Delete ios-simulator:SIM-1",
        || recorder.read(|state| state.devices_deleted.clone()),
    )
    .await;
    assert_eq!(output["deviceID"], "ios-simulator:SIM-1");
}

#[tokio::test]
async fn release_and_take_over_confirm_and_use_runs_without_a_yes() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, false).await;
    let device = json!({ "deviceId": "ios-device:0001" });
    let confirmed = json!({ "deviceId": "ios-device:0001", "confirm": true });
    server.call("use_device", device.clone()).await.output();
    assert_eq!(recorder.read(|state| state.used.clone()), ["ios-device:0001"]);

    for name in ["release_device", "take_over_device"] {
        let refused = server.call(name, device.clone()).await;
        assert!(refused.is_error(), "{name}");
        assert!(refused.text().contains(r#""code":"confirmation_required""#), "{name}");
        assert!(!refused.text().contains("cannot be undone"), "{name}");
    }
    assert!(recorder.read(|state| state.released.is_empty() && state.taken_over.is_empty()));

    server.call("release_device", confirmed.clone()).await.output();
    assert_eq!(recorder.read(|state| state.released.clone()), ["ios-device:0001"]);
    server.call("take_over_device", confirmed.clone()).await.output();
    assert_eq!(recorder.read(|state| state.taken_over.clone()), ["ios-device:0001"]);
    // `use` accepts a confirm it does not need: it is the client's word, never an argument.
    server.call("use_device", confirmed).await.output();
}

#[tokio::test]
async fn release_device_asks_the_person_and_a_no_leaves_the_device_alone() {
    for answer in [true, false] {
        let recorder = Recorder::default();
        let person = answering(&recorder, json!({ "confirm": answer }));
        let mut server = Server::eliciting(daemon(&recorder, ONE, false), person).await;
        server.call("release_device", json!({ "deviceId": "ios-device:0001" })).await;
        recorder.read(|state| {
            assert!(state.questions[0].contains("Stop using ios-device:0001"), "{:?}", state.questions);
            assert_eq!(state.released.len(), usize::from(answer));
        });
    }
}

#[tokio::test]
async fn restart_adb_server_waits_for_confirm_and_says_what_it_does() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, false).await;
    let refused = server.call("restart_adb_server", json!({})).await;
    assert!(refused.is_error());
    assert!(refused.text().contains(r#""code":"confirmation_required""#));
    assert!(refused.text().contains(ADB_SERVER_RESTART_WARNING), "{}", refused.text());
    assert!(!refused.text().contains(".."), "{}", refused.text());
    assert!(!refused.text().contains("cannot be undone"));
    assert_eq!(recorder.read(|state| state.adb_restarts), 0);

    let done = server.call("restart_adb_server", json!({ "confirm": true })).await;
    assert_eq!(done.output()["restarted"], true);
    assert_eq!(recorder.read(|state| state.adb_restarts), 1);
}

#[tokio::test]
async fn restart_adb_server_asks_the_person_with_the_warning() {
    for answer in [true, false] {
        let recorder = Recorder::default();
        let person = answering(&recorder, json!({ "confirm": answer }));
        let mut server = Server::eliciting(daemon(&recorder, ONE, false), person).await;
        server.call("restart_adb_server", json!({})).await;
        recorder.read(|state| {
            assert_eq!(state.questions.len(), 1);
            assert!(state.questions[0].contains(ADB_SERVER_RESTART_WARNING.trim_end_matches('.')));
            assert_eq!(state.adb_restarts, u32::from(answer));
        });
    }
}

#[tokio::test]
async fn with_elicitation_the_person_decides() {
    for answer in [true, false] {
        let recorder = Recorder::default();
        let person = answering(&recorder, json!({ "confirm": answer }));
        let mut server = Server::eliciting(daemon(&recorder, ONE, false), person).await;
        let result = server.call("delete_capture", json!({ "captureIds": ["a", "b"] })).await;
        recorder.read(|state| {
            assert_eq!(state.questions, ["Delete 2 Captures from the gallery. This cannot be undone."]);
            assert_eq!(state.deleted.len(), usize::from(answer));
        });
        assert_eq!(result.is_error(), !answer);
        if answer {
            let decision = result.output()["userDecision"].as_str().unwrap();
            assert!(decision.starts_with("The user confirmed this in the client"), "{decision}");
        } else {
            assert!(result.text().contains(r#""code":"confirmation_declined""#), "{}", result.text());
        }
    }
}

#[tokio::test]
async fn a_question_closed_without_a_choice_changes_nothing_and_sends_the_agent_on() {
    let recorder = Recorder::default();
    let person: Person = Box::new(|_| json!({ "action": "cancel" }));
    let mut server = Server::eliciting(daemon(&recorder, ONE, true), person).await;
    for (name, arguments) in [("delete_capture", json!({ "captureIds": ["a"] })), ("set_clipboard", clipboard_write())]
    {
        let text = server.call(name, arguments).await.text();
        assert!(text.contains(r#""code":"confirmation_unanswered""#), "{text}");
        assert!(text.contains("Go on with what does not need it"), "{text}");
    }
    recorder.read(|state| {
        assert!(state.deleted.is_empty());
        assert_eq!(state.writes, [false]);
    });
}

#[tokio::test]
async fn an_ambiguous_device_is_asked_once_and_the_call_runs_again_on_the_chosen_one() {
    let recorder = Recorder::default();
    let person: Person = Box::new({
        let recorder = recorder.clone();
        move |params| {
            let offered = params["requestedSchema"]["properties"]["deviceId"]["oneOf"].as_array().unwrap();
            let offered = offered.iter().map(|choice| choice["const"].as_str().unwrap().to_owned());
            recorder.read(|state| state.questions.extend(offered));
            json!({ "action": "accept", "content": { "deviceId": "ios:two" } })
        }
    });
    let mut server = Server::eliciting(daemon(&recorder, SEVERAL, false), person).await;
    let result = server.call("wait_for_settled", json!({ "applicationId": "com.example.app" })).await;
    // The chosen device's wait times out: the decision rides inside the failure's JSON.
    let payload = result.error();
    assert_eq!(payload["code"], "timeout");
    assert_eq!(
        payload["userDecision"],
        "The user chose Phone ios:two (ios simulator, ref-ios:two) in the client; pass deviceId \"ios:two\" next \
         time."
    );
    recorder.read(|state| {
        assert_eq!(state.waited_on, ["@started", "ios:two"]);
        assert_eq!(state.questions, ["ios:one", "ios:two"]);
    });
}

#[tokio::test]
async fn without_elicitation_an_ambiguous_device_says_how_to_name_one() {
    let recorder = Recorder::default();
    let mut server = Server::start(daemon(&recorder, SEVERAL, false), None).await;
    let result = server.call("wait_for_settled", json!({ "applicationId": "com.example.app" })).await;
    assert!(result.is_error());
    assert!(result.text().contains("list_devices"), "{}", result.text());
    assert_eq!(recorder.read(|state| state.waited_on.clone()), ["@started"]);
}

fn clipboard_write() -> Value {
    json!({ "operation": "write", "text": "hello" })
}

#[tokio::test]
async fn the_daemons_confirmation_is_asked_with_its_summary_and_the_call_repeats_confirmed() {
    let recorder = Recorder::default();
    let person = answering(&recorder, json!({ "confirm": true }));
    let mut server = Server::eliciting(daemon(&recorder, ONE, true), person).await;
    server.call("set_clipboard", clipboard_write()).await.output();
    recorder.read(|state| {
        assert_eq!(state.questions, [CLIPBOARD_SUMMARY]);
        // Refused unconfirmed, then repeated inside the confirmation.
        assert_eq!(state.writes, [false, true]);
    });
    // The daemon remembers the effect for the Session: no second ask, and the repeat goes out
    // unconfirmed (the server keeps no confirmation of its own).
    server.call("set_clipboard", clipboard_write()).await.output();
    recorder.read(|state| {
        assert_eq!(state.questions, [CLIPBOARD_SUMMARY]);
        assert_eq!(state.writes, [false, true, false]);
    });
}

#[tokio::test]
async fn confirm_from_the_agent_reaches_the_daemon_and_is_not_a_tool_argument() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, true).await;
    let mut arguments = clipboard_write();
    arguments["confirm"] = json!(true);
    server.call("set_clipboard", arguments).await.output();
    assert_eq!(recorder.read(|state| state.writes.clone()), [true]);
}

#[tokio::test]
async fn a_no_leaves_the_daemons_refusal_unanswered_and_nothing_runs_again() {
    let recorder = Recorder::default();
    let person = answering(&recorder, json!({ "confirm": false }));
    let mut server = Server::eliciting(daemon(&recorder, ONE, true), person).await;
    let result = server.call("set_clipboard", clipboard_write()).await;
    assert!(result.text().contains(r#""code":"confirmation_declined""#), "{}", result.text());
    assert_eq!(recorder.read(|state| state.writes.clone()), [false]);
}

#[tokio::test]
async fn without_elicitation_the_daemons_confirmation_reaches_the_agent() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, true).await;
    let result = server.call("set_clipboard", clipboard_write()).await;
    assert!(result.is_error());
    assert!(result.text().contains(r#""code":"confirmation_required""#));
    assert!(result.text().contains("confirm: true"), "{}", result.text());
    assert_eq!(recorder.read(|state| state.writes.clone()), [false]);
}

#[tokio::test]
async fn set_location_takes_the_daemons_confirmation_through_the_same_ask() {
    let recorder = Recorder::default();
    let person = answering(&recorder, json!({ "confirm": true }));
    let mut server = Server::eliciting(daemon(&recorder, ONE, true), person).await;
    let arguments = json!({ "operation": "set", "latitude": -23.55, "longitude": -46.63 });
    server.call("set_location", arguments).await.output();
    recorder.read(|state| {
        assert_eq!(state.questions, [LOCATION_SUMMARY]);
        assert_eq!(state.writes, [false, true]);
    });
}

#[tokio::test]
async fn a_scenario_confirmation_applies_to_the_same_contents_and_resolved_device() {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join("example.trail");
    std::fs::write(&file, "original").unwrap();
    let recorder = Recorder::default();
    let changed = file.clone();
    let person: Person = Box::new(move |_| {
        std::fs::write(&changed, "changed").unwrap();
        json!({ "action": "accept", "content": { "confirm": true } })
    });
    let mut server = Server::eliciting(daemon(&recorder, ONE, false), person).await;
    server.call("run_scenario", json!({ "path": file, "deviceId": "ios" })).await;
    recorder.read(|state| {
        assert_eq!(state.questions, ["original", "original"]);
        assert_eq!(state.writes, [false, true]);
        assert_eq!(state.used.last().map(String::as_str), Some("ios-simulator:one"));
    });
}

#[test]
fn a_scenario_confirmation_needs_a_canonical_device_id() {
    for id in ["ios", "@started", "ios-simulator:", "ios-simulator:one two"] {
        assert!(!trail_mcp::human_input::is_canonical_device_id(id), "{id}");
    }
}

#[tokio::test]
async fn a_scenario_refusal_that_names_no_device_is_not_asked() {
    let daemon = FakeDaemon::new(Handlers {
        validate_scenario: Some(Box::new(|()| {
            Ok(model(json!({
                "valid": true,
                "diagnostics": [],
                "summary": { "name": "Example", "app": "com.example.app", "steps": 1, "variables": [] },
            })))
        })),
        start_scenario_run: Some(Box::new(|_| {
            Err(TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, "Confirm data erasure."))
        })),
        ..Handlers::default()
    });
    let person: Person = Box::new(|_| panic!("nothing to confirm without a device"));
    let mut server = Server::eliciting(daemon, person).await;
    let result = server.call("run_scenario", json!({ "source": "original", "deviceId": "ios" })).await;
    assert_eq!(result.error()["code"], "confirmation_required");
}

#[tokio::test]
async fn declining_a_scenario_leaves_the_plan_unconfirmed() {
    let recorder = Recorder::default();
    let person: Person = Box::new(|_| json!({ "action": "decline" }));
    let mut server = Server::eliciting(daemon(&recorder, ONE, false), person).await;
    let result = server.call("run_scenario", json!({ "source": "original" })).await;
    assert!(result.is_error());
    assert_eq!(recorder.read(|state| state.writes.clone()), [false]);
}

#[tokio::test]
async fn incompatible_instance_targets_never_reach_the_confirmation_question() {
    let recorder = Recorder::default();
    let mut server = unattended(&recorder, false).await;
    let id = "ios-instance:0123456789abcdef0123456789abcdef";
    for (tool, target, code) in [
        ("take_over_device", id, "capability_unavailable"),
        ("forget_device", id, "capability_unavailable"),
        ("delete_device", id, "capability_unavailable"),
        ("release_device", id, "capability_unavailable"),
        ("discard_instance", "ios-simulator:SIM-1", "invalid_argument"),
    ] {
        for confirmed in [false, true] {
            let result = server.call(tool, json!({"deviceId": target, "confirm": confirmed})).await;
            assert!(result.is_error(), "{tool}");
            assert!(result.text().contains(code), "{tool}: {}", result.text());
            assert!(!result.text().contains("confirmation_required"));
        }
    }
    let valid = server.call("discard_instance", json!({"deviceId": id})).await;
    assert!(valid.text().contains("confirmation_required"), "{}", valid.text());
    recorder.read(|state| {
        assert!(state.devices_deleted.is_empty());
        assert!(state.forgotten.is_empty());
    });
}
