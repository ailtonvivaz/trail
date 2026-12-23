use pulseaudio::protocol::{Command, ProtocolError, ServerInfo, SinkInfo, SubscriptionMask};
use trail_base::EventStream;
use trail_tools::{HostSoundOutputs, SoundOutputDevice};

use crate::connection::Connection;
use crate::followed::{self, Followed};

/// What PulseAudio offers when there is no output at all.
const NO_OUTPUT: &[u8] = b"auto_null";

#[derive(Debug, Default, Clone, PartialEq, Eq)]
struct Reading {
    outputs: Vec<SoundOutputDevice>,
    default_output: Option<String>,
}

impl Reading {
    fn new(sinks: &[SinkInfo], server: &ServerInfo) -> Self {
        let outputs: Vec<SoundOutputDevice> = sinks
            .iter()
            .filter(|sink| sink.name.as_bytes() != NO_OUTPUT)
            .map(|sink| {
                let id = sink.name.to_string_lossy().into_owned();
                let name = sink.description.as_ref().map(|name| name.to_string_lossy().into_owned());
                SoundOutputDevice { name: name.unwrap_or_else(|| id.clone()), id, is_shared: false }
            })
            .collect();
        let default_output = server.default_sink_name.as_ref().map(|name| name.to_string_lossy().into_owned());
        let default_output = default_output.filter(|id| outputs.iter().any(|output| output.id == *id));
        Self { outputs, default_output }
    }
}

impl followed::Reading for Reading {
    const EVENTS: SubscriptionMask = SubscriptionMask::SINK.union(SubscriptionMask::SERVER);

    fn read(server: &mut Connection) -> Result<Self, ProtocolError> {
        let sinks: Vec<SinkInfo> = server.request(&Command::GetSinkInfoList)?;
        let info: ServerInfo = server.request(&Command::GetServerInfo)?;
        Ok(Self::new(&sinks, &info))
    }
}

/// The computer's outputs as its sound server names them.
pub struct LinuxHostSoundOutputs {
    followed: Followed<Reading>,
}

impl LinuxHostSoundOutputs {
    pub fn start() -> Self {
        Self { followed: Followed::start() }
    }
}

impl HostSoundOutputs for LinuxHostSoundOutputs {
    fn outputs(&self) -> Vec<SoundOutputDevice> {
        self.followed.current().outputs
    }

    fn default_output(&self) -> Option<String> {
        self.followed.current().default_output
    }

    fn changes(&self) -> Option<EventStream<()>> {
        Some(self.followed.changes())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sink(name: &std::ffi::CStr, description: Option<&std::ffi::CStr>) -> SinkInfo {
        SinkInfo { name: name.into(), description: description.map(Into::into), ..Default::default() }
    }

    #[test]
    fn an_output_has_its_description_and_the_stand_in_for_none_is_left_out() {
        let sinks =
            [sink(c"analog", Some(c"Speakers")), sink(c"hdmi", None), sink(c"auto_null", Some(c"Dummy Output"))];
        let server =
            |default: &std::ffi::CStr| ServerInfo { default_sink_name: Some(default.into()), ..Default::default() };
        let device = |id: &str, name: &str| SoundOutputDevice { id: id.into(), name: name.into(), is_shared: false };
        let outputs = vec![device("analog", "Speakers"), device("hdmi", "hdmi")];
        assert_eq!(
            Reading::new(&sinks, &server(c"analog")),
            Reading { outputs: outputs.clone(), default_output: Some("analog".into()) }
        );
        assert_eq!(Reading::new(&sinks, &server(c"auto_null")), Reading { outputs, default_output: None });
    }
}
