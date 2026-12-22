//! Crashes: the routes, and the guard around an action.

use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use serde_json::json;
use tokio::sync::watch;
use trail_base::{Buffering, DeviceNamespace, EventSender, TrailErrorCode, TrailResult, event_stream};
use trail_diagnostics::{
    CrashEvidence, CrashEvidenceProvider, CrashEvidenceSubscription, CrashKind, CrashLogSignal, CrashProcessExit,
    CrashSource, CrashSourceKind, CrashSystemReport, CrashWatchTarget,
};
use trail_session::PassiveSessionAccess;

use crate::support::{ACTION, APPLICATION, CORRELATION, DEVICE, Daemon, client};

/// A platform whose evidence the test sends by hand.
#[derive(Default)]
struct Provider {
    sender: Mutex<Option<EventSender<TrailResult<CrashEvidence>>>>,
    watching: watch::Sender<bool>,
}

#[async_trait]
impl CrashEvidenceProvider<PassiveSessionAccess> for Provider {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn watch(&self, _: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<CrashEvidenceSubscription> {
        let (sender, events) = event_stream(Buffering::Unbounded);
        *self.sender.lock().unwrap() = Some(sender);
        self.watching.send_replace(true);
        Ok(CrashEvidenceSubscription::new(events, || async {}))
    }

    async fn history(&self, _: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<Vec<CrashSystemReport>> {
        Ok(Vec::new())
    }
}

/// A process's own crash log and its exit: one live crash.
fn crashed() -> [CrashEvidence; 2] {
    let now = SystemTime::now();
    let of = |kind| CrashSource::new(kind, None, None, None, now, None);
    let source = of(CrashSourceKind::ProcessLog);
    let mut signal = CrashLogSignal::new(Some(42), now, CrashKind::SwiftFatal, source);
    signal.application_id = Some(APPLICATION.to_owned());
    signal.process_name = Some("Example App".to_owned());
    signal.message = Some("Example.swift:1: Fatal error: boom".to_owned());
    let exit = CrashProcessExit::new(
        42,
        Some(APPLICATION.to_owned()),
        "Example App",
        now,
        of(CrashSourceKind::ProcessExit),
        None,
        None,
    );
    [CrashEvidence::LogSignal(signal), CrashEvidence::ProcessExited(exit)]
}

fn tap() -> serde_json::Value {
    client(json!({
        "actionId": ACTION,
        "action": { "scope": "physical", "kind": "tap", "point": { "x": 0.25, "y": 0.75 } },
        "completion": {
            "mode": "dispatch",
            "timeoutMilliseconds": 500,
            "pollIntervalMilliseconds": 10,
            "quietWindowMilliseconds": 20,
        },
    }))
}

#[tokio::test]
async fn a_host_without_crash_capture_lists_nothing_and_refuses_what_names_a_crash() {
    let daemon = Daemon::new();
    let listed = daemon.json("listCrashes", &json!({ "deviceId": DEVICE })).await;
    assert_eq!(listed["crashes"], json!([]));
    assert_eq!(listed["metadata"]["correlationId"], CORRELATION);

    for (operation, body) in [
        ("readCrash", json!({ "crashId": "crash-1" })),
        ("exportCrash", json!({ "crashId": "crash-1", "directory": "/Users/dev/crashes" })),
    ] {
        let refused = daemon.refusal(operation, &body).await;
        assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable, "{operation}");
        assert_eq!(refused.message, "Crash capture is not available on this host.");
    }
    let deleted = daemon.json("deleteCrashes", &json!({ "crashIds": ["crash-1"] })).await;
    assert_eq!(deleted["deleted"], json!([]));
    for body in [json!({}), json!({ "crashIds": [], "filter": {} })] {
        let refused = daemon.refusal("deleteCrashes", &body).await;
        assert_eq!(refused.message, "A crash deletion takes exactly one of crashIds and filter.");
    }
}

#[tokio::test]
async fn a_crash_of_a_watched_device_fails_the_next_action_and_is_listed_read_and_deleted() {
    let provider = Arc::new(Provider::default());
    let daemon = Daemon::with_crash_providers(vec![provider.clone()]);
    daemon.application.start_device_follow().await;
    let mut changes = daemon.application.observe_crashes().unwrap();
    // The first action opens the Session, which makes the device this daemon's to watch.
    daemon.json("performInputAction", &tap()).await;
    let patience = Duration::from_secs(10);
    tokio::time::timeout(patience, provider.watching.subscribe().wait_for(|watching| *watching))
        .await
        .unwrap()
        .unwrap();

    let sender = provider.sender.lock().unwrap().clone().unwrap();
    for evidence in crashed() {
        sender.send(Ok(evidence));
    }
    tokio::time::timeout(patience, changes.next()).await.unwrap().unwrap();

    let refused = daemon.refusal("performInputAction", &tap()).await;
    assert_eq!(refused.code, TrailErrorCode::ApplicationCrashed);
    assert_eq!(refused.detail_value("crashOccurredBeforeRequest"), Some("true"));
    let crash = refused.detail_value("crashId").unwrap().to_owned();

    let listed = daemon.json("listCrashes", &json!({ "deviceId": DEVICE })).await;
    assert_eq!(listed["crashes"][0]["id"], crash.as_str());
    let read = daemon.json("readCrash", &json!({ "crashId": crash, "detail": "full" })).await;
    assert_eq!(read["summary"]["applicationId"], APPLICATION);
    assert_eq!(read["report"]["id"], crash.as_str());
    assert!(read["path"].as_str().unwrap().ends_with(&crash));
    let deleted = daemon.json("deleteCrashes", &json!({ "filter": { "deviceId": DEVICE } })).await;
    assert_eq!(deleted["deleted"], json!([crash]));

    daemon.application.begin_shutdown().await;
}
