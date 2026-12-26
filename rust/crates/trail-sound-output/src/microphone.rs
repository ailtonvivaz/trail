//! The computer's inputs as a microphone for the devices, for the systems that never ask the user
//! about one program: either they all may record or, where the system has such a setting, none may.

use std::io;
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult, this_host};
use trail_logging::LogValue;
use trail_tools::{HostMicrophone, HostMicrophoneRecording, MicrophoneInput, PcmSink};

use crate::LOG;
use crate::followed::FollowedSoundDevices;

/// The first sound is held until there is this much, 0.06 s of mono 16-bit samples at 48 kHz:
/// whoever plays it as it comes then has some left when a block is late.
const CUSHION: usize = 48_000 * 2 * 6 / 100;

/// The inputs at one moment.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct SoundInputReading {
    pub inputs: Vec<MicrophoneInput>,
    pub default_input: Option<String>,
}

impl SoundInputReading {
    /// A default that is not one of the inputs is none.
    pub fn new(inputs: Vec<MicrophoneInput>, default_input: Option<String>) -> Self {
        let default_input = default_input.filter(|id| inputs.iter().any(|input| input.id == *id));
        Self { inputs, default_input }
    }
}

/// Told when a recording ends and nobody asked for it.
pub type SoundInputFailure = Arc<dyn Fn() + Send + Sync>;

/// Starts recording one input as headerless, mono, signed 16-bit PCM at 48 kHz.
pub type OpenSoundInput =
    Box<dyn Fn(&str, SoundInputFailure, PcmSink) -> io::Result<Box<dyn HostMicrophoneRecording>> + Send + Sync>;

/// Whether the system lets the user's programs record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SoundInputAccess {
    Allowed,
    /// The user turned it off.
    Denied,
    /// Whoever manages the computer turned it off.
    Restricted,
}

pub struct SoundInputMicrophone {
    inputs: FollowedSoundDevices<SoundInputReading>,
    open: OpenSoundInput,
    access: Box<dyn Fn() -> SoundInputAccess + Send + Sync>,
}

impl SoundInputMicrophone {
    pub fn new(inputs: FollowedSoundDevices<SoundInputReading>, open: OpenSoundInput) -> Self {
        Self { inputs, open, access: Box::new(|| SoundInputAccess::Allowed) }
    }

    /// For a system with a setting that keeps programs from recording. `access` reads it, and never asks
    /// the user.
    pub fn with_access(mut self, access: impl Fn() -> SoundInputAccess + Send + Sync + 'static) -> Self {
        self.access = Box::new(access);
        self
    }

    fn check_access(&self) -> TrailResult<()> {
        match (self.access)() {
            SoundInputAccess::Allowed => Ok(()),
            SoundInputAccess::Denied | SoundInputAccess::Restricted => Err(TrailError::new(
                TrailErrorCode::Forbidden,
                concat!(
                    "Let desktop apps use the microphone in the privacy settings of ",
                    this_host!(),
                    ", then try again."
                ),
            )
            .detail("reason", "microphone_permission_denied")),
        }
    }
}

#[async_trait]
impl HostMicrophone for SoundInputMicrophone {
    fn permission(&self) -> String {
        match (self.access)() {
            SoundInputAccess::Allowed => "authorized",
            SoundInputAccess::Denied => "denied",
            SoundInputAccess::Restricted => "restricted",
        }
        .to_owned()
    }

    async fn request_access(&self) -> TrailResult<()> {
        self.check_access()
    }

    fn inputs(&self) -> Vec<MicrophoneInput> {
        self.inputs.current().inputs
    }

    fn default_input(&self) -> Option<String> {
        self.inputs.current().default_input
    }

    fn changes(&self) -> Option<EventStream<()>> {
        Some(self.inputs.observe())
    }

    fn capture(
        &self,
        input: Option<&str>,
        on_failure: SoundInputFailure,
        on_pcm: PcmSink,
    ) -> TrailResult<Box<dyn HostMicrophoneRecording>> {
        self.check_access()?;
        let reading = self.inputs.current();
        let Some(input) = input.map(str::to_owned).or_else(|| reading.default_input.clone()) else {
            return Err(unavailable());
        };
        if !reading.inputs.iter().any(|known| known.id == input) {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                concat!(
                    "That input is no longer connected to ",
                    this_host!(),
                    ". Choose another one from get_microphone."
                ),
            )
            .detail("field", "input"));
        }
        (self.open)(&input, on_failure, cushioned(on_pcm)).map_err(|error| {
            LOG.debug("Could not open the microphone", &[("error", LogValue::error(&error))]);
            unavailable()
        })
    }
}

fn unavailable() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        concat!("The microphone of ", this_host!(), " is unavailable."),
    )
}

fn cushioned(on_pcm: PcmSink) -> PcmSink {
    let held = Mutex::new(Some(Vec::with_capacity(CUSHION)));
    Arc::new(move |pcm| {
        let mut held = held.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(first) = &mut *held else { return on_pcm(pcm) };
        first.extend_from_slice(pcm);
        if first.len() >= CUSHION {
            on_pcm(first);
            *held = None;
        }
    })
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc;
    use std::time::Duration;

    use super::*;
    use crate::SoundDeviceList;

    struct List(SoundInputReading);

    impl SoundDeviceList<SoundInputReading> for List {
        fn read(&mut self) -> io::Result<SoundInputReading> {
            Ok(self.0.clone())
        }

        fn changed(&mut self, wait: Duration) -> io::Result<bool> {
            std::thread::sleep(wait);
            Ok(false)
        }
    }

    struct Recording;

    impl HostMicrophoneRecording for Recording {
        fn stop(&self) {}
    }

    async fn microphone(default: &str) -> (SoundInputMicrophone, mpsc::Receiver<String>) {
        let inputs = vec![MicrophoneInput { id: "mic".into(), name: "Microphone".into() }];
        let reading = SoundInputReading::new(inputs, Some(default.into()));
        let (opened, inputs) = mpsc::channel();
        let followed = FollowedSoundDevices::start(move || Ok(Box::new(List(reading.clone()))));
        let microphone = SoundInputMicrophone::new(
            followed,
            Box::new(move |input, _, _| {
                opened.send(input.to_owned()).unwrap();
                Ok(Box::new(Recording))
            }),
        );
        let mut changes = microphone.changes().unwrap();
        while microphone.inputs().is_empty() {
            changes.next().await.unwrap();
        }
        (microphone, inputs)
    }

    #[tokio::test]
    async fn the_default_input_is_recorded_unless_one_is_chosen_and_a_missing_one_is_refused() {
        let capture = |microphone: &SoundInputMicrophone, input: Option<&str>| {
            microphone.capture(input, Arc::new(|| {}), Arc::new(|_| {})).err().map(|error| error.code)
        };
        let (with_default, opened) = microphone("mic").await;
        assert_eq!(capture(&with_default, None), None);
        assert_eq!(capture(&with_default, Some("mic")), None);
        assert_eq!(capture(&with_default, Some("gone")), Some(TrailErrorCode::TargetNotFound));
        assert_eq!(opened.try_iter().collect::<Vec<_>>(), ["mic", "mic"]);

        let (without_default, opened) = microphone("speakers").await;
        assert_eq!(capture(&without_default, None), Some(TrailErrorCode::CapabilityUnavailable));
        assert_eq!(opened.try_iter().count(), 0);
    }

    #[tokio::test]
    async fn a_microphone_the_system_keeps_from_programs_says_so_and_is_never_opened() {
        for (access, permission) in [(SoundInputAccess::Denied, "denied"), (SoundInputAccess::Restricted, "restricted")]
        {
            let (microphone, opened) = microphone("mic").await;
            let microphone = microphone.with_access(move || access);
            let refused = microphone.capture(None, Arc::new(|| {}), Arc::new(|_| {})).err();
            assert_eq!(microphone.permission(), permission);
            assert_eq!(microphone.request_access().await.unwrap_err().code, TrailErrorCode::Forbidden);
            assert_eq!(refused.map(|error| error.code), Some(TrailErrorCode::Forbidden));
            assert_eq!(opened.try_iter().count(), 0);
        }
    }

    #[test]
    fn the_first_sound_waits_for_a_cushion_and_the_rest_passes_as_it_comes() {
        let (sounds, heard) = mpsc::channel();
        let sink = cushioned(Arc::new(move |pcm| sounds.send(pcm.len()).unwrap()));
        [CUSHION - 2, 2, 4].iter().for_each(|length| sink(&vec![0; *length]));
        assert_eq!(heard.try_iter().collect::<Vec<_>>(), [CUSHION, 4]);
    }
}
