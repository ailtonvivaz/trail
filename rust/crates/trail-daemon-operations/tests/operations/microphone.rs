//! The microphone's routes over the wire.

use serde_json::json;
use trail_base::TrailErrorCode;
use trail_session::testing::FakeSessionStage;

use crate::support::{Daemon, client};

#[tokio::test]
async fn a_host_without_a_microphone_provider_offers_no_source_and_refuses_one() {
    let daemon = Daemon::new();
    let state = daemon.json("getMicrophone", &client(json!({}))).await;
    assert_eq!(state["supportedSources"], json!([]));

    let body = client(json!({ "source": "silence", "applicationId": "com.example.app" }));
    let refused = daemon.refusal("setMicrophone", &body).await;
    assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(daemon.count(FakeSessionStage::Create), 0);
}

#[tokio::test]
async fn a_preset_is_saved_listed_and_deleted() {
    let daemon = Daemon::new();
    let app = json!({ "applicationId": "com.example.app" });
    let selection = json!({ "source": "speech", "applicationId": "com.example.app", "text": "Hello" });
    let body = json!({ "id": "", "name": "Greeting", "selection": selection });
    let saved = daemon.json("saveMicrophonePreset", &body).await;
    assert_eq!(saved["presets"][0]["pinned"], true);
    assert_eq!(saved["presets"][0]["selection"], selection);
    assert_eq!(daemon.json("listMicrophonePresets", &app).await, saved);

    let id = saved["presets"][0]["id"].clone();
    let delete = json!({ "id": id, "applicationId": "com.example.app" });
    let deleted = daemon.json("deleteMicrophonePreset", &delete).await;
    assert_eq!(deleted["presets"], json!([]));
}

#[tokio::test]
async fn a_host_without_the_driver_refuses_to_read_or_change_it() {
    let daemon = Daemon::new();
    let read = json!({ "clientKind": "cli", "clientInstanceId": "ada" });
    let change = json!({ "clientKind": "cli", "clientInstanceId": "ada", "action": "install" });
    for (operation, body) in [("getMicrophoneDriver", read), ("changeMicrophoneDriver", change)] {
        let refused = daemon.refusal(operation, &body).await;
        assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable, "{operation}");
    }
}
