//! Where a device plays on the host.

use trail_api as api;
use trail_tools::{SoundOutputPreference, SoundOutputState};

pub fn sound_output_state(state: &SoundOutputState) -> api::SoundOutputState {
    api::SoundOutputState {
        device_id: state.device_id.as_str().to_owned(),
        unsupported_reason: state.support.unsupported.map(|reason| reason.as_str().to_owned()),
        needs_driver: state.support.needs_driver,
        output: state.preference.output.clone().unwrap_or_else(|| SoundOutputPreference::SYSTEM.to_owned()),
        output_name: state.preference.output_name.clone(),
        output_available: state.output_available,
        muted: state.preference.muted,
        mute_for_agents: state.preference.mute_for_agents,
        silence: state.silence.map(|silence| silence.as_str().to_owned()),
        agent_using: state.agent_using,
        recent_agent: state.recent_agent.clone(),
        played: state.played,
        shows_control: state.shows_control,
        level: state.level,
        outputs: state
            .outputs
            .iter()
            .take(64)
            .map(|output| api::SoundOutputDevice { id: output.id.clone(), name: output.name.clone() })
            .collect(),
        default_output: state.default_output.clone(),
    }
}
