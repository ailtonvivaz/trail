//! The server remembers what it last showed the agent, so the wait that follows needs no baseline.

use std::sync::Arc;

use serde_json::{Value, json};
use trail_client_models::*;
use trail_mcp::observation_memory::ObservationMemory;

use crate::daemon::{FakeDaemon, Handlers, Invocation, Server, metadata, model};
use crate::fixtures;

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const APPLICATION: &str = "com.example.Sample";
const OTHER: &str = "com.example.Other";
const NO_OBSERVATION: &str = "No screen to wait from yet. Read the screen with snapshot (or act with an input tool \
                              such as tap) first, then wait for a change; or use wait_for_settled to wait for the \
                              screen to stop moving.";

fn reference(application: &str, mutation: u64) -> ObservationReference {
    model(json!({
        "snapshotId": format!("snapshot-{mutation}"),
        "deviceId": DEVICE,
        "applicationId": application,
        "sessionId": "session",
        "generation": 1,
        "mutationSequence": mutation,
        "semanticFingerprint": "a".repeat(64),
    }))
}

#[test]
fn an_observation_is_found_by_device_and_application_and_the_newest_replaces_the_older() {
    let memory = ObservationMemory::default();
    let second = reference(APPLICATION, 2);
    let other = reference(OTHER, 3);
    assert_eq!(memory.last_observation(DEVICE, None), None);
    memory.record(&reference(APPLICATION, 1), None, None);
    memory.record(&other, None, None);
    memory.record(&second, None, None);
    let semantic = |device: &str, application: Option<&str>| {
        memory.last_observation(device, application).map(|observation| observation.semantic)
    };
    assert_eq!(semantic(DEVICE, Some(APPLICATION)), Some(second.clone()));
    assert_eq!(semantic(DEVICE, Some(OTHER)), Some(other));
    assert_eq!(semantic("android:other", Some(APPLICATION)), None);
    // No application named: the device's latest observation.
    assert_eq!(semantic(DEVICE, None), Some(second));
}

#[test]
fn a_device_named_by_selector_finds_what_was_recorded_under_that_selector() {
    let memory = ObservationMemory::default();
    let observed = reference(APPLICATION, 1);
    memory.record(&observed, None, Some("@started"));
    for device in ["@started", DEVICE] {
        let found = memory.last_observation(device, Some(APPLICATION)).unwrap();
        assert_eq!(found.semantic, observed);
    }
}

#[test]
fn a_newer_semantic_observation_drops_the_older_visual_reference() {
    let memory = ObservationMemory::default();
    let visual: VisualObservationReference = model(json!({
        "deviceId": DEVICE,
        "sessionId": "session",
        "generation": 1,
        "mutationSequence": 1,
        "epoch": 1,
        "sequence": 1,
        "fingerprint": "b".repeat(64),
    }));
    memory.record(&reference(APPLICATION, 1), Some(&visual), None);
    memory.record(&reference(APPLICATION, 2), None, None);
    assert_eq!(memory.last_observation(DEVICE, Some(APPLICATION)).unwrap().visual, None);
}

#[test]
fn two_memories_do_not_share_state() {
    let (first, second) = (ObservationMemory::default(), ObservationMemory::default());
    first.record(&reference(APPLICATION, 1), None, None);
    assert_eq!(second.last_observation(DEVICE, Some(APPLICATION)), None);
}

#[test]
fn concurrent_recordings_and_lookups_keep_a_value() {
    let memory = ObservationMemory::default();
    std::thread::scope(|scope| {
        for index in 0..50 {
            let memory = &memory;
            scope.spawn(move || {
                memory.record(&reference(APPLICATION, index), None, None);
                memory.last_observation(DEVICE, Some(APPLICATION));
            });
        }
    });
    assert!(memory.last_observation(DEVICE, Some(APPLICATION)).is_some());
}

/// A wait that answers a change, echoing the references it was given.
fn daemon(mut handlers: Handlers) -> Arc<FakeDaemon> {
    handlers.wait_for_synchronization = Some(Box::new(|request| {
        Ok(model(json!({
            "synchronization": {
                "mode": request.policy.mode,
                "signal": request.policy.signal,
                "terminal": "changed",
                "changed": true,
                "observationCount": 1,
                "timing": { "totalNanoseconds": 1 },
            },
            "metadata": metadata(),
        })))
    }));
    FakeDaemon::new(handlers)
}

fn snapshot() -> PerceptionSnapshot {
    model(fixtures::full_snapshot_wire(DEVICE, APPLICATION))
}

fn reading_snapshots() -> Arc<FakeDaemon> {
    daemon(Handlers {
        capture_perception_snapshot: Some(Box::new(|_| Ok(snapshot()))),
        ..Handlers::default()
    })
}

fn target() -> Value {
    json!({ "deviceId": DEVICE, "applicationId": APPLICATION })
}

fn change_wait() -> Value {
    json!({ "deviceId": DEVICE, "applicationId": APPLICATION, "signal": "semantic" })
}

fn waits(daemon: &FakeDaemon) -> Vec<Option<ObservationReference>> {
    daemon
        .invocations()
        .into_iter()
        .filter_map(|invocation| match invocation {
            Invocation::WaitForSynchronization { baseline, .. } => Some(baseline),
            _ => None,
        })
        .collect()
}

#[tokio::test]
async fn snapshot_then_change_starts_from_the_snapshot() {
    let daemon = reading_snapshots();
    let mut server = Server::start(daemon.clone(), None).await;
    server.call("snapshot", target()).await.output();
    server.call("wait_for_screen_change", change_wait()).await.output();
    assert_eq!(waits(&daemon), [Some(snapshot().reference())]);
}

fn tap_receipt(synchronization: Option<Value>) -> ActionReceipt {
    let mut wire = json!({
        "actionId": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
        "deviceId": DEVICE,
        "sessionId": "session",
        "generation": 1,
        "sequence": 1,
        "kind": "tap",
        "scope": "element",
        "outcome": "performed",
        "action": { "kind": "tap", "scope": "element" },
        "timing": {
            "queueNanoseconds": 1,
            "resolutionNanoseconds": 1,
            "dispatchNanoseconds": 1,
            "totalNanoseconds": 3,
        },
        "metadata": metadata(),
    });
    if let Some(synchronization) = synchronization {
        wire["synchronization"] = synchronization;
    }
    model(wire)
}

#[tokio::test]
async fn action_then_change_starts_from_the_actions_screen() {
    let receipt = tap_receipt(Some(fixtures::full_synchronization_wire(DEVICE, APPLICATION)));
    let expected = receipt.synchronization.as_ref().unwrap().terminal_snapshot.as_ref().unwrap().reference();
    let daemon = daemon(Handlers {
        perform_input: Some(Box::new(move |_| Ok(receipt.clone()))),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon.clone(), None).await;
    let arguments = json!({
        "deviceId": DEVICE,
        "query": { "label": "Wi-Fi" },
        "completion": { "mode": "change", "signal": "semantic" },
    });
    server.call("tap", arguments).await.output();
    server.call("wait_for_screen_change", change_wait()).await.output();
    assert_eq!(waits(&daemon), [Some(expected)]);
}

#[tokio::test]
async fn scroll_then_change_starts_from_the_scrolls_screen() {
    let daemon = daemon(Handlers {
        scroll: Some(Box::new(|_| {
            Ok(model(json!({
                "deviceId": DEVICE,
                "applicationId": APPLICATION,
                "scroll": { "swipes": 1, "direction": "down", "reachedEnd": false },
                "terminalSnapshot": fixtures::full_snapshot_wire(DEVICE, APPLICATION),
                "metadata": metadata(),
            })))
        })),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon.clone(), None).await;
    server.call("scroll", target()).await.output();
    server.call("wait_for_screen_change", change_wait()).await.output();
    assert_eq!(waits(&daemon), [Some(snapshot().reference())]);
}

#[tokio::test]
async fn an_action_without_a_wait_stores_nothing() {
    let receipt = tap_receipt(None);
    let daemon = daemon(Handlers {
        perform_input: Some(Box::new(move |_| Ok(receipt.clone()))),
        ..Handlers::default()
    });
    let mut server = Server::start(daemon.clone(), None).await;
    server.call("tap", json!({ "deviceId": DEVICE, "query": { "label": "Wi-Fi" } })).await.output();
    let refusal = server.call("wait_for_screen_change", change_wait()).await.refusal();
    assert_eq!(refusal, NO_OBSERVATION);
    assert_eq!(waits(&daemon), []);
}

#[tokio::test]
async fn a_fresh_server_has_no_observation_whatever_another_saw() {
    let daemon = reading_snapshots();
    let mut first = Server::start(daemon.clone(), None).await;
    let mut second = Server::start(daemon, None).await;
    first.call("snapshot", target()).await.output();
    assert_eq!(second.call("wait_for_screen_change", change_wait()).await.refusal(), NO_OBSERVATION);
}
