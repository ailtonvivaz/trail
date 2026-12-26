use super::{SoundOutputDestination, SoundOutputPreference};

/// Why nobody hears a device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SoundOutputSilence {
    /// The person turned the sound off.
    Person,
    /// It stays silent while an agent uses the device.
    Agent,
}

impl SoundOutputSilence {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Person => "person",
            Self::Agent => "agent",
        }
    }
}

/// The one place that decides whether a device is heard on the host and whether the quick mute
/// shows. Every client shows the result.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SoundOutputPolicy {
    pub preference: SoundOutputPreference,
    /// The chosen output can play. True when the choice names none. Without it the device plays on
    /// the host's current one.
    pub output_available: bool,
    pub agent_using: bool,
    /// Someone turned the sound on for the rest of this agent's use.
    pub unmuted_for_agent: bool,
    pub can_silence: bool,
    pub played: bool,
}

impl SoundOutputPolicy {
    pub fn new(preference: SoundOutputPreference) -> Self {
        Self {
            preference,
            output_available: true,
            agent_using: false,
            unmuted_for_agent: false,
            can_silence: true,
            played: false,
        }
    }

    pub fn silence(&self) -> Option<SoundOutputSilence> {
        if !self.can_silence {
            None
        } else if self.preference.muted {
            Some(SoundOutputSilence::Person)
        } else if self.preference.mute_for_agents && self.agent_using && !self.unmuted_for_agent {
            Some(SoundOutputSilence::Agent)
        } else {
            None
        }
    }

    pub fn destination(&self) -> SoundOutputDestination {
        if self.silence().is_some() {
            return SoundOutputDestination::Silent;
        }
        if self.preference.output.is_none() {
            return SoundOutputDestination::Original;
        }
        match self.preference.fixed_output() {
            Some(id) if self.output_available => SoundOutputDestination::Device { id: id.to_owned() },
            _ => SoundOutputDestination::System,
        }
    }

    /// Only once the device made a sound: most apps never do. Then while there is something to
    /// decide: nobody hears it, or an agent's sound is heard and the person may want it off.
    pub fn shows_control(&self) -> bool {
        self.played && (self.silence().is_some() || (self.preference.mute_for_agents && self.agent_using))
    }

    /// Muting and unmuting apply to the agent's use, not to the person's choice.
    pub fn changes_only_agent_use(&self) -> bool {
        self.preference.mute_for_agents && self.agent_using && !self.preference.muted
    }
}
