//! The computer's inputs as headerless, mono, signed 16-bit PCM at 48 kHz.
#![allow(unsafe_code)]

use std::io;
use std::ptr::null_mut;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use trail_logging::{Area, LogValue, Logger};
use trail_sound_output::{
    FollowedSoundDevices, SoundInputAccess, SoundInputFailure, SoundInputMicrophone, SoundInputReading,
};
use trail_tools::{HostMicrophoneRecording, MicrophoneInput, PcmSink};
use trail_windows::ComApartment;
use windows::Devices::Enumeration::{DeviceAccessInformation, DeviceAccessStatus, DeviceClass};
use windows::Win32::Media::Audio::{AUDCLNT_BUFFERFLAGS_SILENT, IAudioCaptureClient, IAudioClient};

use crate::endpoints::{Endpoint, Endpoints, Flow};
use crate::event::Event;
use crate::stream;
use crate::system_devices::SystemDevices;

static LOG: Logger = Logger::new(Area::Media, "microphone");

const CHANNELS: u16 = 1;
const FRAME: usize = 2;
/// The sound the stream keeps for a thread that is late: 0.1 s.
const KEPT_FRAMES: usize = 48_000 / 10;
/// An input that left does not wake its thread: it is asked again this often.
const CHECK_INTERVAL: Duration = Duration::from_millis(200);

/// The microphones Windows offers, for as long as its privacy settings let desktop apps record.
pub fn host_microphone() -> SoundInputMicrophone {
    let inputs = FollowedSoundDevices::start(|| Ok(Box::new(SystemDevices::open(Flow::Input, reading)?)));
    SoundInputMicrophone::new(inputs, Box::new(record)).with_access(access)
}

fn reading(endpoints: Vec<Endpoint>, default_input: Option<String>) -> SoundInputReading {
    let input = |Endpoint { id, name }| MicrophoneInput { id, name };
    SoundInputReading::new(endpoints.into_iter().map(input).collect(), default_input)
}

/// Only reads the setting: Windows never asks the user about a desktop app.
fn access() -> SoundInputAccess {
    let status = ComApartment::enter().and_then(|_apartment| {
        Ok(DeviceAccessInformation::CreateFromDeviceClass(DeviceClass::AudioCapture)?.CurrentStatus()?)
    });
    match status {
        Ok(DeviceAccessStatus::DeniedByUser) => SoundInputAccess::Denied,
        Ok(DeviceAccessStatus::DeniedBySystem) => SoundInputAccess::Restricted,
        Ok(_) => SoundInputAccess::Allowed,
        Err(error) => {
            // A recording that is not allowed still fails when it opens.
            LOG.debug("Could not read whether apps may use the microphone", &[("error", LogValue::error(&error))]);
            SoundInputAccess::Allowed
        }
    }
}

struct Signal {
    wake: Event,
    stopped: AtomicBool,
}

struct Recording(Arc<Signal>);

impl HostMicrophoneRecording for Recording {
    fn stop(&self) {
        if !self.0.stopped.swap(true, Ordering::SeqCst) {
            self.0.wake.set();
        }
    }
}

impl Drop for Recording {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Records on a thread of its own, which the recording's end closes. The caller has the recording
/// before the device is opened, so a slow one does not hold it.
fn record(input: &str, on_failure: SoundInputFailure, on_pcm: PcmSink) -> io::Result<Box<dyn HostMicrophoneRecording>> {
    let input = input.to_owned();
    let signal = Arc::new(Signal { wake: Event::new()?, stopped: AtomicBool::new(false) });
    let recording = Recording(signal.clone());
    std::thread::Builder::new().name("trail-microphone".to_owned()).spawn(move || {
        let Err(error) = listen(&input, &signal, &on_pcm) else { return };
        if !signal.stopped.swap(true, Ordering::SeqCst) {
            LOG.debug("The microphone stopped on its own", &[("error", LogValue::error(&error))]);
            on_failure();
        }
    })?;
    Ok(Box::new(recording))
}

fn listen(input: &str, signal: &Signal, on_pcm: &PcmSink) -> io::Result<()> {
    let _apartment = ComApartment::enter()?;
    let stream = Stream::start(&Endpoints::open(Flow::Input)?, input, &signal.wake)?;
    let mut pcm = Vec::new();
    while !signal.stopped.load(Ordering::SeqCst) {
        signal.wake.wait(CHECK_INTERVAL)?;
        while stream.next(&mut pcm)? {
            if signal.stopped.load(Ordering::SeqCst) {
                break;
            }
            on_pcm(&pcm);
        }
    }
    Ok(())
}

struct Stream {
    client: IAudioClient,
    capture: IAudioCaptureClient,
}

impl Stream {
    fn start(endpoints: &Endpoints, input: &str, wake: &Event) -> windows::core::Result<Self> {
        let client = stream::open(&endpoints.device(Some(input))?, CHANNELS, KEPT_FRAMES, wake)?;
        // SAFETY: a stream that was just opened.
        unsafe {
            let capture = client.GetService()?;
            client.Start()?;
            Ok(Self { client, capture })
        }
    }

    /// Puts the oldest sound the device has in `pcm`; false when there is none.
    fn next(&self, pcm: &mut Vec<u8>) -> windows::core::Result<bool> {
        pcm.clear();
        // SAFETY: a live stream. The device lends `frames` whole frames, which are copied before they
        // are given back; what it calls silent is not read.
        unsafe {
            if self.capture.GetNextPacketSize()? == 0 {
                return Ok(false);
            }
            let (mut data, mut frames, mut flags) = (null_mut(), 0, 0);
            self.capture.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
            let size = frames as usize * FRAME;
            if size == 0 || data.is_null() || flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0 {
                pcm.resize(size, 0);
            } else {
                pcm.extend_from_slice(std::slice::from_raw_parts(data, size));
            }
            self.capture.ReleaseBuffer(frames)?;
        }
        Ok(!pcm.is_empty())
    }
}

impl Drop for Stream {
    fn drop(&mut self) {
        // SAFETY: a live stream.
        if let Err(error) = unsafe { self.client.Stop() } {
            LOG.debug("The input was already gone", &[("error", LogValue::error(&error))]);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc;

    use trail_sound_output::SoundDeviceList;

    use super::*;

    const WAIT: Duration = Duration::from_secs(5);

    #[test]
    fn the_inputs_of_this_computer_are_read_and_its_default_is_one_of_them() {
        let mut list = SystemDevices::open(Flow::Input, reading).unwrap();
        let reading = list.read().unwrap();
        assert_eq!(reading.default_input.is_some(), !reading.inputs.is_empty());
        assert!(reading.inputs.iter().all(|input| !input.id.is_empty() && !input.name.is_empty()));
    }

    /// Reading it opens nothing and asks nobody.
    #[test]
    fn whether_apps_may_record_is_known_to_the_system() {
        let _apartment = ComApartment::enter().unwrap();
        DeviceAccessInformation::CreateFromDeviceClass(DeviceClass::AudioCapture).unwrap().CurrentStatus().unwrap();
    }

    #[test]
    fn an_input_that_is_not_there_is_a_failure_told_once() {
        let (failures, failed) = mpsc::channel();
        let recording =
            record("none", Arc::new(move || failures.send(()).unwrap()), Arc::new(|_| panic!("no sound"))).unwrap();
        assert_eq!(failed.recv_timeout(WAIT), Ok(()));
        recording.stop();
        assert_eq!(failed.recv_timeout(WAIT), Err(mpsc::RecvTimeoutError::Disconnected));
    }
}
