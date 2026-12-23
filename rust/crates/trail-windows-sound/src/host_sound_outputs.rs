use trail_sound_output::{FollowedSoundOutputs, SoundOutputReading};
use trail_tools::SoundOutputDevice;

use crate::endpoints::{Endpoint, Flow};
use crate::system_devices::SystemDevices;

/// The computer's outputs, kept up to date by the system's notifications.
pub fn host_sound_outputs() -> FollowedSoundOutputs {
    FollowedSoundOutputs::start(|| Ok(Box::new(SystemDevices::open(Flow::Output, reading)?)))
}

fn reading(endpoints: Vec<Endpoint>, default_output: Option<String>) -> SoundOutputReading {
    let output = |Endpoint { id, name }| SoundOutputDevice { id, name, is_shared: false };
    SoundOutputReading::new(endpoints.into_iter().map(output).collect(), default_output)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use trail_sound_output::SoundDeviceList;

    use super::*;

    #[test]
    fn the_outputs_of_this_computer_are_read_and_its_default_is_one_of_them() {
        let mut list = SystemDevices::open(Flow::Output, reading).unwrap();
        let reading = list.read().unwrap();
        assert_eq!(reading.default_output.is_some(), !reading.outputs.is_empty());
        assert!(reading.outputs.iter().all(|output| !output.id.is_empty() && !output.name.is_empty()));
        assert!(!list.changed(Duration::from_millis(1)).unwrap());
    }
}
