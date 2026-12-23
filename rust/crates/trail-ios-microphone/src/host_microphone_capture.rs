//! The Mac's inputs as headerless, mono, signed 16-bit PCM at 48 kHz.
//!
//! Access is requested only by `request_access`, which runs on an explicit choice of the Mac's
//! microphone. A capture starts later, when the device records, and only checks that access.
//! Inputs are listed through Core Audio, never AVFoundation: listing capture devices there can
//! show the system's microphone prompt.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, PoisonError, Weak};

use async_trait::async_trait;
use dispatch2::{DispatchQueue, GlobalQueueIdentifier};
use objc2_core_audio::{kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices};
use trail_base::{Buffering, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_logging::LogValue;
use trail_tools::{HostMicrophone, HostMicrophoneRecording, MicrophoneInput, PcmSink};

use crate::native::{self, CaptureError, CaptureSession, PropertyListener};
use crate::{LOG, MicrophoneAudio};

pub struct MacHostMicrophone {
    excluded: HashSet<String>,
}

impl MacHostMicrophone {
    /// The Mac's inputs without `excluded` ids (Trail's own virtual input, which would play the
    /// device back to itself).
    pub fn new(excluded: impl IntoIterator<Item = String>) -> Self {
        Self { excluded: excluded.into_iter().collect() }
    }

    fn check_access() -> TrailResult<()> {
        if native::microphone_authorization() == "authorized" {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::Forbidden, "Allow microphone access in System Settings, then try again.")
            .detail("reason", "microphone_permission_denied"))
    }
}

type Session = Arc<Mutex<Option<CaptureSession>>>;

/// Releases the session; whether it was still running.
fn stop_if_running(session: &Session) -> bool {
    let running = session.lock().unwrap_or_else(PoisonError::into_inner).take();
    running.is_some()
}

struct Capture(Session);

impl HostMicrophoneRecording for Capture {
    fn stop(&self) {
        stop_if_running(&self.0);
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        stop_if_running(&self.0);
    }
}

#[async_trait]
impl HostMicrophone for MacHostMicrophone {
    fn permission(&self) -> String {
        native::microphone_authorization().to_owned()
    }

    async fn request_access(&self) -> TrailResult<()> {
        if native::microphone_authorization() == "notDetermined" {
            let (answered, mut answer) = tokio::sync::mpsc::unbounded_channel();
            native::request_microphone_access(move || {
                // The caller may have stopped waiting.
                let _ = answered.send(());
            });
            // A closed channel means the request could not be made; the check below says so.
            answer.recv().await;
        }
        Self::check_access()
    }

    fn inputs(&self) -> Vec<MicrophoneInput> {
        native::audio_devices()
            .into_iter()
            .filter_map(|device| {
                if !native::has_input(device) {
                    return None;
                }
                let id = native::device_uid(device).filter(|id| !self.excluded.contains(id))?;
                let name = native::device_name(device).unwrap_or_else(|| id.clone());
                Some(MicrophoneInput { id, name })
            })
            .collect()
    }

    /// By its Core Audio UID, the id a capture opens.
    fn default_input(&self) -> Option<String> {
        match native::default_input_device() {
            Ok(device) => device.and_then(native::device_uid),
            Err(status) => {
                LOG.debug("Could not read the Mac's default input", &[("status", LogValue::public(status))]);
                None
            }
        }
    }

    /// Signals each input plugged in or out and each change of the default input.
    fn changes(&self) -> Option<EventStream<()>> {
        Some(device_changes(kAudioHardwarePropertyDefaultInputDevice))
    }

    fn capture(
        &self,
        input: Option<&str>,
        on_failure: Arc<dyn Fn() + Send + Sync>,
        on_pcm: PcmSink,
    ) -> TrailResult<Box<dyn HostMicrophoneRecording>> {
        Self::check_access()?;
        let session: Session = Arc::default();
        let watched: Weak<Mutex<Option<CaptureSession>>> = Arc::downgrade(&session);
        // AVFoundation can post several notifications for one failure. Finish once, outside the
        // notification stack on which the session may still be locked.
        let failed: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
            let (watched, on_failure) = (watched.clone(), on_failure.clone());
            DispatchQueue::global_queue(GlobalQueueIdentifier::Priority(
                dispatch2::DispatchQueueGlobalPriority::Default,
            ))
            .exec_async(move || {
                if watched.upgrade().is_some_and(|session| stop_if_running(&session)) {
                    on_failure();
                }
            });
        });
        {
            let mut running = session.lock().unwrap_or_else(PoisonError::into_inner);
            let started = CaptureSession::start(input, MicrophoneAudio::SAMPLE_RATE, on_pcm, failed);
            *running = Some(started.map_err(|error| {
                match error {
                    CaptureError::InputGone => TrailError::new(
                        TrailErrorCode::TargetNotFound,
                        "That input is no longer connected to the Mac. Choose another one from get_microphone.",
                    )
                    .detail("field", "input"),
                    CaptureError::Unavailable => {
                        TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Mac's microphone is unavailable.")
                    }
                }
            })?);
        }
        Ok(Box::new(Capture(session)))
    }
}

/// Signals each audio device plugged in or out and each change of the default one `default_device`
/// names.
pub(crate) fn device_changes(default_device: u32) -> EventStream<()> {
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let queue = DispatchQueue::new("trail.microphone.inputs", None);
    let listeners: Vec<PropertyListener> = [kAudioHardwarePropertyDevices, default_device]
        .into_iter()
        .filter_map(|selector| {
            let changed = sender.clone();
            let added = PropertyListener::add(native::SYSTEM_OBJECT, native::address(selector), &queue, move || {
                changed.send(());
            });
            match added {
                Ok(listener) => Some(listener),
                Err(status) => {
                    LOG.debug("Could not follow the Mac's audio devices", &[("status", LogValue::public(status))]);
                    None
                }
            }
        })
        .collect();
    sender.on_termination(move |_| drop(listeners));
    stream
}
