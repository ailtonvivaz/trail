//! The computer's outputs as Trail offers them.

use trail_base::EventStream;
use trail_tools::{HostSoundOutputs, SoundOutputDevice};

use crate::followed::FollowedSoundDevices;

/// The outputs at one moment.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct SoundOutputReading {
    pub outputs: Vec<SoundOutputDevice>,
    pub default_output: Option<String>,
}

impl SoundOutputReading {
    /// A default that is not one of the outputs is none.
    pub fn new(outputs: Vec<SoundOutputDevice>, default_output: Option<String>) -> Self {
        let default_output = default_output.filter(|id| outputs.iter().any(|output| output.id == *id));
        Self { outputs, default_output }
    }
}

pub type FollowedSoundOutputs = FollowedSoundDevices<SoundOutputReading>;

impl HostSoundOutputs for FollowedSoundOutputs {
    fn outputs(&self) -> Vec<SoundOutputDevice> {
        self.current().outputs
    }

    fn default_output(&self) -> Option<String> {
        self.current().default_output
    }

    fn changes(&self) -> Option<EventStream<()>> {
        Some(self.observe())
    }
}

#[cfg(test)]
mod tests {
    use std::io;
    use std::sync::{Mutex, mpsc};
    use std::time::Duration;

    use super::*;
    use crate::SoundDeviceList;

    struct List(mpsc::Receiver<SoundOutputReading>, SoundOutputReading);

    impl SoundDeviceList<SoundOutputReading> for List {
        fn read(&mut self) -> io::Result<SoundOutputReading> {
            Ok(self.1.clone())
        }

        fn changed(&mut self, wait: Duration) -> io::Result<bool> {
            match self.0.recv_timeout(wait) {
                Ok(reading) => {
                    self.1 = reading;
                    Ok(true)
                }
                Err(mpsc::RecvTimeoutError::Timeout) => Ok(false),
                Err(error) => Err(io::Error::other(error)),
            }
        }
    }

    fn speakers() -> SoundOutputReading {
        let device = SoundOutputDevice { id: "1".into(), name: "Speakers".into(), is_shared: false };
        SoundOutputReading::new(vec![device], Some("1".into()))
    }

    #[test]
    fn a_default_that_is_not_an_output_is_none() {
        assert_eq!(speakers().default_output.as_deref(), Some("1"));
        assert_eq!(SoundOutputReading::new(speakers().outputs, Some("2".into())).default_output, None);
    }

    #[tokio::test]
    async fn an_observer_hears_each_change_and_the_end_of_the_list_leaves_none() {
        let (changes, received) = mpsc::channel();
        let received = Mutex::new(Some(received));
        let outputs = FollowedSoundOutputs::start(move || {
            let received = received.lock().unwrap().take().ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
            Ok(Box::new(List(received, SoundOutputReading::default())))
        });
        let mut changed = outputs.changes().unwrap();
        changed.next().await.unwrap();

        changes.send(speakers()).unwrap();
        changed.next().await.unwrap();
        assert_eq!((outputs.outputs(), outputs.default_output()), (speakers().outputs, Some("1".into())));

        drop(changes);
        changed.next().await.unwrap();
        assert_eq!((outputs.outputs(), outputs.default_output()), (vec![], None));
    }
}
