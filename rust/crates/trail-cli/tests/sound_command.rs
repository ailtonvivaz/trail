//! `trail sound`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{SoundOutput, SoundOutputChange, SoundOutputState};

fn state(device_id: &str) -> SoundOutputState {
    SoundOutputState {
        device_id: device_id.to_owned(),
        unsupported_reason: None,
        needs_driver: false,
        output: SoundOutputState::SYSTEM.to_owned(),
        output_name: None,
        output_available: true,
        muted: false,
        mute_for_agents: true,
        silence: Some("agent".to_owned()),
        agent_using: true,
        recent_agent: None,
        played: false,
        shows_control: true,
        level: None,
        outputs: vec![SoundOutput { id: "a".to_owned(), name: "Speakers".to_owned() }],
        default_output: Some("a".to_owned()),
    }
}

struct SoundBackend {
    harness: Harness,
    changes: Mutex<Vec<SoundOutputChange>>,
}

#[async_trait]
impl DaemonEnvironment for SoundBackend {
    async fn sound_output(&self, device_id: &str) -> TrailClientResult<SoundOutputState> {
        Ok(state(device_id))
    }

    async fn change_sound_output(
        &self,
        device_id: &str,
        change: SoundOutputChange,
    ) -> TrailClientResult<SoundOutputState> {
        locked(&self.changes).push(change);
        Ok(state(device_id))
    }
}

command_environment!(SoundBackend);
unused_families!(SoundBackend:
    ApplicationEnvironment, ObservationEnvironment, LocationEnvironment, NetworkEnvironment, ScreenReaderEnvironment,
    RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[tokio::test]
async fn status_is_the_default_and_each_subcommand_sends_its_change() {
    let backend = SoundBackend {
        harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:default"),
        changes: Mutex::default(),
    };
    assert_eq!(run(&backend, &["sound"]).await, 0);
    assert_eq!(
        backend.harness.output().replace(trail_base::THE_HOST, "the Mac"),
        "Sound: silent while an agent uses the device\nOutput: the Mac's current output\nAgents: silent while one uses the device\n  a  Speakers (current)\n"
    );

    let commands =
        [&["sound", "mute"][..], &["sound", "unmute"], &["sound", "output", "system"], &["sound", "agents", "hear"]];
    for arguments in commands {
        assert_eq!(run(&backend, arguments).await, 0, "{arguments:?}");
    }
    assert_eq!(
        *locked(&backend.changes),
        [
            SoundOutputChange::Muted(true),
            SoundOutputChange::Muted(false),
            SoundOutputChange::Output("system".to_owned()),
            SoundOutputChange::MuteForAgents(false),
        ]
    );
}
