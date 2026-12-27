//! `get_sound_output` and `set_sound_output`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use trail_client::TrailClientResult;
use trail_client_models::{SoundOutput, SoundOutputChange, SoundOutputState};
use trail_mcp::client::TrailMcpClient;

use crate::tools::more_support::{Log, Session};

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    State(String),
    Change(String, SoundOutputChange),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

fn state(device_id: &str, silence: Option<&str>) -> SoundOutputState {
    SoundOutputState {
        device_id: device_id.to_owned(),
        unsupported_reason: None,
        needs_driver: false,
        output: SoundOutputState::SYSTEM.to_owned(),
        output_name: None,
        output_available: true,
        muted: false,
        mute_for_agents: true,
        silence: silence.map(str::to_owned),
        agent_using: true,
        recent_agent: None,
        played: true,
        shows_control: true,
        level: None,
        outputs: vec![SoundOutput { id: "hdmi".to_owned(), name: "Screen".to_owned() }],
        default_output: None,
    }
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn sound_output(&self, device_id: &str) -> TrailClientResult<SoundOutputState> {
        self.log.push(Invocation::State(device_id.into()));
        Ok(state(device_id, Some("agent")))
    }

    async fn change_sound_output(
        &self,
        change: &SoundOutputChange,
        device_id: &str,
    ) -> TrailClientResult<SoundOutputState> {
        self.log.push(Invocation::Change(device_id.into(), change.clone()));
        Ok(state(device_id, None))
    }
}

#[tokio::test]
async fn an_agent_reads_its_device_and_changes_one_thing_at_a_time() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some("ios:default")).await;

    let read = session.call("get_sound_output", json!({})).await;
    let changed = session.call("set_sound_output", json!({ "deviceId": "ios:one", "muted": false })).await;
    session.call("set_sound_output", json!({ "output": "hdmi" })).await;
    session.call("set_sound_output", json!({ "muteForAgents": false })).await;
    session.call("set_sound_output", json!({ "output": "hdmi", "muted": true })).await.refusal();
    session.call("set_sound_output", json!({})).await.refusal();

    assert_eq!(
        read.output(),
        &json!({ "deviceId": "ios:default", "heard": false, "silence": "agent", "played": true, "needsDriver": false,
            "output": "system", "outputAvailable": true, "muteForAgents": true, "outputs": [{ "id": "hdmi", "name": "Screen" }] })
    );
    assert_eq!(changed.output()["heard"], true);
    assert_eq!(
        client.log.entries(),
        [
            Invocation::State("ios:default".into()),
            Invocation::Change("ios:one".into(), SoundOutputChange::Muted(false)),
            Invocation::Change("ios:default".into(), SoundOutputChange::Output("hdmi".into())),
            Invocation::Change("ios:default".into(), SoundOutputChange::MuteForAgents(false)),
        ]
    );
}
