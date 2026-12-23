//! Where a simulator or emulator plays its sound on the Mac.

use serde::{Deserialize, Serialize};

use crate::{TrailClientError, TrailClientErrorCode, validate_resolved_device_id};

/// One of the Mac's audio outputs, as macOS names it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SoundOutput {
    pub id: String,
    pub name: String,
}

/// Where a simulator or emulator plays its sound on the Mac, and what is true now.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SoundOutputState {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    /// Why the output cannot change: `physicalDevice`, `startedOutsideTrail` or `unavailable`.
    #[serde(rename = "unsupportedReason", skip_serializing_if = "Option::is_none")]
    pub unsupported_reason: Option<String>,
    /// Silence needs Trail's audio driver, which is missing or out of date.
    #[serde(rename = "needsDriver")]
    pub needs_driver: bool,
    /// `system` or an output's ID, which `outputs` lists while it is connected.
    pub output: String,
    /// The chosen output's name, also while it is not connected; absent for `system`.
    #[serde(rename = "outputName", skip_serializing_if = "Option::is_none")]
    pub output_name: Option<String>,
    /// The chosen output can play. Without it the device plays on the Mac's current one.
    #[serde(rename = "outputAvailable")]
    pub output_available: bool,
    /// The person turned the sound off.
    pub muted: bool,
    /// The person wants it silent while an agent uses the device, whatever the output.
    #[serde(rename = "muteForAgents")]
    pub mute_for_agents: bool,
    /// Why nobody hears the device now: `person` or `agent`; absent when it is heard.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub silence: Option<String>,
    #[serde(rename = "agentUsing")]
    pub agent_using: bool,
    /// The agent that stopped less than two minutes ago and still counts as using the device.
    #[serde(rename = "recentAgent", skip_serializing_if = "Option::is_none")]
    pub recent_agent: Option<String>,
    pub played: bool,
    /// The quick mute has something to offer now.
    #[serde(rename = "showsControl")]
    pub shows_control: bool,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub level: Option<f64>,
    pub outputs: Vec<SoundOutput>,
    #[serde(rename = "defaultOutput", skip_serializing_if = "Option::is_none")]
    pub default_output: Option<String>,
}

impl SoundOutputState {
    /// Plays on the Mac's current output.
    pub const SYSTEM: &str = "system";
    /// Asks for silence, whoever uses the device. The state says it as `muted`.
    pub const NONE: &str = "none";

    /// What the chosen output is called, connected or not.
    pub fn chosen_name(&self) -> &str {
        self.outputs
            .iter()
            .find(|output| output.id == self.output)
            .map(|output| output.name.as_str())
            .or(self.output_name.as_deref())
            .unwrap_or(&self.output)
    }
}

/// One change of a device's sound output.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SoundOutputChange {
    /// `system`, `none` or the ID of one of the Mac's outputs. The person's choice: an agent cannot
    /// make it.
    Output(String),
    /// While an agent uses a device that agents mute, lasts until it finishes.
    Muted(bool),
    /// Silent while an agent uses the device. The person's choice too.
    MuteForAgents(bool),
}

impl SoundOutputChange {
    /// The body that makes this change to the device's sound output.
    pub fn change_request(
        &self,
        device_id: impl Into<String>,
        client_kind: trail_api::ClientKind,
        client_instance_id: impl Into<String>,
    ) -> trail_api::SoundOutputChangeRequest {
        let (output, muted, mute_for_agents) = match self {
            Self::Output(output) => (Some(output.clone()), None, None),
            Self::Muted(muted) => (None, Some(*muted), None),
            Self::MuteForAgents(mute) => (None, None, Some(*mute)),
        };
        trail_api::SoundOutputChangeRequest {
            device_id: device_id.into(),
            client_kind,
            client_instance_id: client_instance_id.into(),
            output,
            muted,
            mute_for_agents,
        }
    }
}

// Reading the wire.

impl TryFrom<trail_api::SoundOutputState> for SoundOutputState {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SoundOutputState) -> Result<Self, TrailClientError> {
        validate_resolved_device_id(&source.device_id, "soundOutput")?;
        if source.level.is_some_and(|level| !(0.0..=1.0).contains(&level)) {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon returned an invalid sound level.",
            ));
        }
        Ok(Self {
            device_id: source.device_id,
            unsupported_reason: source.unsupported_reason,
            needs_driver: source.needs_driver,
            output: source.output,
            output_name: source.output_name,
            output_available: source.output_available,
            muted: source.muted,
            mute_for_agents: source.mute_for_agents,
            silence: source.silence,
            agent_using: source.agent_using,
            recent_agent: source.recent_agent,
            played: source.played,
            shows_control: source.shows_control,
            level: source.level,
            outputs: source
                .outputs
                .into_iter()
                .map(|output| SoundOutput { id: output.id, name: output.name })
                .collect(),
            default_output: source.default_output,
        })
    }
}
