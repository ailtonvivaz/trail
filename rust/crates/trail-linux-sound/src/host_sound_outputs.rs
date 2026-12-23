use pulseaudio::protocol::{Command, ServerInfo, SinkInfo, SubscriptionMask};
use trail_sound_output::{FollowedSoundOutputs, SoundOutputReading};
use trail_tools::SoundOutputDevice;

use crate::server_list::ServerList;

/// What PulseAudio offers when there is no output at all.
const NO_OUTPUT: &[u8] = b"auto_null";

/// The computer's outputs as its sound server names them, kept up to date by the server's events.
pub fn host_sound_outputs() -> FollowedSoundOutputs {
    FollowedSoundOutputs::start(|| {
        ServerList::open(SubscriptionMask::SINK, |server| {
            let sinks: Vec<SinkInfo> = server.request(&Command::GetSinkInfoList)?;
            Ok(reading(&sinks, &server.request(&Command::GetServerInfo)?))
        })
    })
}

fn reading(sinks: &[SinkInfo], server: &ServerInfo) -> SoundOutputReading {
    let outputs = sinks
        .iter()
        .filter(|sink| sink.name.as_bytes() != NO_OUTPUT)
        .map(|sink| {
            let id = sink.name.to_string_lossy().into_owned();
            let name = sink.description.as_ref().map(|name| name.to_string_lossy().into_owned());
            SoundOutputDevice { name: name.unwrap_or_else(|| id.clone()), id, is_shared: false }
        })
        .collect();
    let default_output = server.default_sink_name.as_ref().map(|name| name.to_string_lossy().into_owned());
    SoundOutputReading::new(outputs, default_output)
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
            reading(&sinks, &server(c"analog")),
            SoundOutputReading { outputs: outputs.clone(), default_output: Some("analog".into()) }
        );
        assert_eq!(reading(&sinks, &server(c"auto_null")), SoundOutputReading { outputs, default_output: None });
    }
}
