use std::io;
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::Duration;

use trail_sound_output::{FollowedSoundOutputs, SoundDeviceList, SoundOutputReading};
use trail_windows::ComApartment;

use crate::endpoints::{EndpointWatch, Endpoints};

/// The computer's outputs, kept up to date by the system's notifications.
pub fn host_sound_outputs() -> FollowedSoundOutputs {
    FollowedSoundOutputs::start(|| Ok(Box::new(SystemOutputs::open()?)))
}

/// The fields are dropped in order: COM is left last.
struct SystemOutputs {
    changes: mpsc::Receiver<()>,
    _watch: EndpointWatch,
    endpoints: Endpoints,
    _apartment: ComApartment,
}

impl SystemOutputs {
    fn open() -> io::Result<Self> {
        let apartment = ComApartment::enter()?;
        let endpoints = Endpoints::open()?;
        let (changed, changes) = mpsc::channel();
        let watch = endpoints.watch(move |_| {
            // Only a list that is ending does not hear it.
            let _ = changed.send(());
        })?;
        Ok(Self { changes, _watch: watch, endpoints, _apartment: apartment })
    }
}

impl SoundDeviceList<SoundOutputReading> for SystemOutputs {
    fn read(&mut self) -> io::Result<SoundOutputReading> {
        Ok(SoundOutputReading::new(self.endpoints.outputs()?, self.endpoints.default_id()?))
    }

    fn changed(&mut self, wait: Duration) -> io::Result<bool> {
        match self.changes.recv_timeout(wait) {
            Ok(()) => Ok(true),
            Err(RecvTimeoutError::Timeout) => Ok(false),
            Err(error @ RecvTimeoutError::Disconnected) => Err(io::Error::other(error)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_outputs_of_this_computer_are_read_and_its_default_is_one_of_them() {
        let mut list = SystemOutputs::open().unwrap();
        let reading = list.read().unwrap();
        assert_eq!(reading.default_output.is_some(), !reading.outputs.is_empty());
        assert!(reading.outputs.iter().all(|output| !output.id.is_empty() && !output.name.is_empty()));
        assert!(!list.changed(Duration::from_millis(1)).unwrap());
    }
}
