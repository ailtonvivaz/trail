use serde::{Deserialize, Serialize};
use trail_base::DeviceId;

use super::SoundOutputSilence;

/// One of the host's audio outputs.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SoundOutputDevice {
    pub id: String,
    pub name: String,
    /// It can connect while another device, not this host, plays on it (Bluetooth). Nothing says so.
    pub is_shared: bool,
}

/// What the person chose for one device. It outlives the daemon, and an agent never changes it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SoundOutputPreference {
    /// `system` or the ID of one of the host's outputs. `None` until the person chooses: Trail leaves
    /// the device's own route as it is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    /// What the chosen output is called, to name it while it is away. `None` when `output` names
    /// none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_name: Option<String>,
    /// The person turned the sound off. `output` is what turning it back on returns to.
    pub muted: bool,
    /// Silent while an agent uses the device, whatever the output.
    pub mute_for_agents: bool,
}

impl SoundOutputPreference {
    /// Asks for silence until an output is chosen or the sound is turned on again.
    pub const NONE: &'static str = "none";
    /// Plays on the host's current output.
    pub const SYSTEM: &'static str = "system";

    /// The host output it names; `None` when it follows the host's own.
    pub fn fixed_output(&self) -> Option<&str> {
        self.output.as_deref().filter(|output| *output != Self::SYSTEM)
    }
}

impl Default for SoundOutputPreference {
    fn default() -> Self {
        Self { output: None, output_name: None, muted: false, mute_for_agents: true }
    }
}

/// Where a device's sound goes on the host.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum SoundOutputDestination {
    /// Where it went before Trail changed anything.
    Original,
    System,
    Device {
        id: String,
    },
    /// Nobody hears it; recordings still do.
    Silent,
}

/// A route Trail replaced on a device. The device can keep a route longer than the daemon lives, so
/// it is saved: only what Trail selected is ever undone.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SoundOutputRoute {
    pub original: String,
    pub selected: String,
}

/// What a device plays, as its provider hears it.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct SoundOutputActivity {
    /// 0...1, the peak of the last moment. `None` when this route cannot be measured.
    pub level: Option<f64>,
    /// Seconds since the last audible sample (or since the device last played, when it cannot be
    /// measured). `None` when it played nothing.
    pub heard_ago: Option<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SoundOutputUnsupported {
    PhysicalDevice,
    /// An emulator another tool started plays its own sound.
    StartedOutsideTrail,
    Unavailable,
}

impl SoundOutputUnsupported {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::PhysicalDevice => "physicalDevice",
            Self::StartedOutsideTrail => "startedOutsideTrail",
            Self::Unavailable => "unavailable",
        }
    }
}

/// What a provider can do with a device's sound now.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct SoundOutputSupport {
    pub unsupported: Option<SoundOutputUnsupported>,
    /// Silence needs Trail's audio driver, which is missing or out of date.
    pub needs_driver: bool,
}

impl SoundOutputSupport {
    pub fn unsupported(reason: SoundOutputUnsupported) -> Self {
        Self { unsupported: Some(reason), needs_driver: false }
    }
}

/// A device's sound output: the choice, and what is true now.
#[derive(Debug, Clone, PartialEq)]
pub struct SoundOutputState {
    pub device_id: DeviceId,
    pub support: SoundOutputSupport,
    pub preference: SoundOutputPreference,
    /// The chosen output can play. Without it the device plays on the host's current one.
    pub output_available: bool,
    /// Why nobody hears the device now; `None` when it is heard.
    pub silence: Option<SoundOutputSilence>,
    /// An agent is using the device, or stopped too recently to give the sound back.
    pub agent_using: bool,
    /// The agent that stopped a moment ago and whose silence still lasts; `None` while it works.
    pub recent_agent: Option<String>,
    /// The device made a sound in the current use.
    pub played: bool,
    /// The quick mute has something to offer ([`super::SoundOutputPolicy`]).
    pub shows_control: bool,
    pub level: Option<f64>,
    pub outputs: Vec<SoundOutputDevice>,
    pub default_output: Option<String>,
}

/// Who asks for a change. An agent's lasts while it uses the device and never touches the person's
/// choice.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SoundOutputRequester {
    Person,
    Agent,
}
