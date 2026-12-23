//! `get_microphone`, `set_microphone` and the microphone presets.

use std::sync::Arc;

use async_trait::async_trait;
use futures_util::{StreamExt, stream};
use serde_json::{Map, Value, json};
use trail_api as api;
use trail_client::{TrailClientResult, TrailObserved};
use trail_client_models::*;
use trail_mcp::client::{Observations, TrailMcpClient};
use trail_mcp::skill::CLI_COMMANDS;
use trail_mcp::toolsets::toolset_containing;

use crate::daemon::{model, tool};
use crate::more_support::{Log, Session};

const APPLICATION: &str = "com.example.app";
const TOOLS: [&str; 5] = [
    "get_microphone",
    "set_microphone",
    "list_microphone_presets",
    "save_microphone_preset",
    "delete_microphone_preset",
];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    State(String),
    Set(String, MicrophoneSelection),
    Presets(String),
    Save(MicrophonePreset),
    Delete(String, String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn state() -> MicrophoneState {
    model(json!({
        "deviceId": "ios:one",
        "supportedSources": ["host", "speech"],
        "source": "speech",
        "applicationId": APPLICATION,
        "injecting": true,
        "pending": false,
        "permission": "managedBySimulator",
        "history": [{ "source": "speech", "kind": "started", "timestamp": 42 }],
        "inputs": [{ "id": "built-in", "name": "Built-in Microphone" }],
        "defaultInput": "built-in",
    }))
}

fn preset() -> MicrophonePreset {
    MicrophonePreset {
        id: "one".into(),
        name: "Loop".into(),
        selection: MicrophoneSelection {
            source: "file".into(),
            application_id: Some(APPLICATION.into()),
            path: Some("/tmp/audio.wav".into()),
            r#loop: Some(true),
            ..MicrophoneSelection::default()
        },
        pinned: true,
        used_at: None,
    }
}

fn collection() -> MicrophonePresetCollection {
    MicrophonePresetCollection { application_id: APPLICATION.into(), presets: vec![preset()] }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn microphone(&self, device_id: &str) -> TrailClientResult<MicrophoneState> {
        self.log.push(Invocation::State(device_id.into()));
        Ok(state())
    }

    async fn set_microphone(
        &self,
        selection: &MicrophoneSelection,
        device_id: &str,
    ) -> TrailClientResult<MicrophoneState> {
        self.log.push(Invocation::Set(device_id.into(), selection.clone()));
        Ok(state())
    }

    async fn microphone_presets(&self, application_id: &str) -> TrailClientResult<MicrophonePresetCollection> {
        self.log.push(Invocation::Presets(application_id.into()));
        Ok(collection())
    }

    async fn save_microphone_preset(&self, preset: &MicrophonePreset) -> TrailClientResult<MicrophonePresetCollection> {
        self.log.push(Invocation::Save(preset.clone()));
        Ok(collection())
    }

    async fn delete_microphone_preset(
        &self,
        id: &str,
        application_id: &str,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        self.log.push(Invocation::Delete(id.into(), application_id.into()));
        Ok(MicrophonePresetCollection { application_id: application_id.into(), presets: Vec::new() })
    }

    fn observe_microphone(&self, device_id: &str) -> Observations<api::MicrophoneState> {
        let value: api::MicrophoneState = model(json!({
            "deviceId": device_id,
            "supportedSources": ["silence", "file"],
            "source": "file",
            "injecting": true,
            "pending": false,
            "permission": "notDetermined",
            "history": [],
        }));
        stream::iter([Ok(TrailObserved::Value { value, revision: 4 })]).boxed()
    }

    fn observe_microphone_presets(&self, application_id: &str) -> Observations<api::MicrophonePresetCollection> {
        let value: api::MicrophonePresetCollection = model(json!({ "applicationId": application_id, "presets": [] }));
        stream::iter([Ok(TrailObserved::Value { value, revision: 2 })]).boxed()
    }
}

#[test]
fn microphone_controls_and_saved_inputs_are_discoverable_alongside_the_camera() {
    let camera = toolset_containing("get_camera").unwrap();
    for name in TOOLS {
        assert_eq!(toolset_containing(name), Some(camera), "{name}");
        let command = CLI_COMMANDS.iter().find(|(tool, _)| *tool == name).map(|(_, command)| *command);
        assert!(command.is_some_and(|command| command.starts_with("trail microphone ")), "{name}");
    }
}

#[tokio::test]
async fn get_and_set_select_the_device_and_share_one_result_schema() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:default")).await;

    let arguments = json!({ "deviceId": "ios:one", "source": "speech", "applicationId": APPLICATION, "text": "hello" });
    let change = session.call("set_microphone", arguments).await;
    let read = session.call("get_microphone", json!({})).await;

    // The session holds each answer to its tool's output schema.
    assert_eq!(read.output(), change.output());
    assert_eq!(tool("get_microphone").output_schema, tool("set_microphone").output_schema);
    assert_eq!(change.output()["supportedSources"], json!(["host", "speech"]));
    assert_eq!(change.output()["inputs"], json!([{ "id": "built-in", "name": "Built-in Microphone" }]));
    assert_eq!(
        client.log.entries(),
        [
            Invocation::Set(
                "ios:one".into(),
                MicrophoneSelection {
                    source: "speech".into(),
                    application_id: Some(APPLICATION.into()),
                    text: Some("hello".into()),
                    ..MicrophoneSelection::default()
                },
            ),
            Invocation::State("ios:default".into()),
        ]
    );
}

#[tokio::test]
async fn an_agent_selects_a_real_input_once_the_user_agreed() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:default")).await;
    let mut arguments = json!({ "source": "host", "applicationId": APPLICATION, "input": "built-in" });
    let refused = session.call("set_microphone", arguments.clone()).await;
    assert!(refused.result.to_string().contains("confirmation_required"));
    arguments["confirm"] = json!(true);
    session.call("set_microphone", arguments).await.output();
    assert_eq!(
        client.log.entries(),
        [Invocation::Set(
            "ios:default".into(),
            MicrophoneSelection {
                source: "host".into(),
                application_id: Some(APPLICATION.into()),
                input: Some("built-in".into()),
                ..MicrophoneSelection::default()
            },
        )]
    );
}

#[tokio::test]
async fn saving_and_listing_a_file_preset_returns_its_selection_without_activating_it() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;

    let arguments = json!({
        "applicationId": APPLICATION, "source": "file", "presetId": "one", "name": "Loop",
        "path": "/tmp/audio.wav", "loop": true,
    });
    let saved = session.call("save_microphone_preset", arguments).await;
    let listed = session.call("list_microphone_presets", json!({ "applicationId": APPLICATION })).await;

    assert_eq!(listed.output(), saved.output());
    assert_eq!(tool("list_microphone_presets").output_schema, tool("save_microphone_preset").output_schema);
    assert_eq!(client.log.entries(), [Invocation::Save(preset()), Invocation::Presets(APPLICATION.into())]);
}

#[tokio::test]
async fn deleting_a_preset_requires_confirmation_and_targets_the_named_app() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    let mut arguments = json!({ "applicationId": APPLICATION, "presetId": "one" });
    let fields: &Map<String, Value> = arguments.as_object().unwrap();
    assert!(trail_mcp::human_input::requires_confirmation("delete_microphone_preset", fields));
    arguments["confirm"] = json!(true);
    let result = session.call("delete_microphone_preset", arguments).await;
    assert_eq!(result.output()["presets"], json!([]));
    assert_eq!(client.log.entries(), [Invocation::Delete("one".into(), APPLICATION.into())]);
}

#[tokio::test]
async fn preset_changes_are_scoped_to_the_app_and_need_no_device() {
    let mut session = Session::start(Arc::new(Client::default()), None).await;
    let arguments = json!({ "topic": "microphonePresets", "applicationId": APPLICATION });
    let response = session.call("wait_for_state_change", arguments).await;
    assert_eq!(response.output()["revision"], 2);
    assert_eq!(response.output()["value"]["applicationId"], APPLICATION);
}

#[tokio::test]
async fn a_read_selects_nothing_and_a_write_needs_an_explicit_source() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:one")).await;
    session.call("get_microphone", json!({ "source": "host" })).await.refusal();
    session.call("set_microphone", json!({})).await.refusal();
    assert_eq!(client.log.entries(), []);
}

#[tokio::test]
async fn waiting_for_a_microphone_change_returns_the_selected_devices_next_revision() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:one")).await;
    let response = session.call("wait_for_state_change", json!({ "topic": "microphone", "sinceRevision": 3 })).await;
    let output = response.output();
    assert_eq!(output["revision"], 4);
    assert_eq!(output["changed"], true);
    assert_eq!(output["value"]["deviceId"], "ios:one");
    assert_eq!(output["value"]["injecting"], true);
    assert_eq!(client.log.entries(), []);
}
