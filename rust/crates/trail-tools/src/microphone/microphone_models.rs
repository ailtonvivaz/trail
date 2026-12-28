//! What a device's microphone plays and what is reported about it.

use std::sync::Arc;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::MicrophoneEvent;
use trail_session::DeviceSessionAccess;
use unicode_segmentation::UnicodeSegmentation;

use super::HostMicrophoneRecording;

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MicrophoneSelection {
    pub source: String,
    #[serde(rename = "applicationID", default, skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(rename = "loop", default, skip_serializing_if = "Option::is_none")]
    pub r#loop: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    /// The Mac's input a host source plays, by its ID; absent follows the Mac's default input.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input: Option<String>,
}

impl MicrophoneSelection {
    /// The most characters speech plays.
    pub const SPEECH_LIMIT: usize = 256;

    pub fn of(source: &str, application_id: Option<&str>) -> Self {
        Self { source: source.to_owned(), application_id: application_id.map(str::to_owned), ..Self::default() }
    }

    /// The same audio: what a preset or a recent entry stands for, whatever the app.
    pub fn same_audio(&self, other: &Self) -> bool {
        self.source == other.source
            && self.path == other.path
            && self.r#loop.unwrap_or(false) == other.r#loop.unwrap_or(false)
            && self.text == other.text
            && self.voice == other.voice
            && self.language == other.language
    }

    pub fn validated_for_preset(self) -> TrailResult<Self> {
        if self.source != "file" && self.source != "speech" {
            return Err(invalid("source", "Only files and speech can be saved as microphone presets."));
        }
        if self.application_id.is_none() {
            return Err(invalid("applicationId", "Choose an app for this microphone preset."));
        }
        self.validate_fields()?;
        Ok(self)
    }

    pub fn validated(self, device_id: &DeviceId, previous_application_id: Option<&str>) -> TrailResult<Self> {
        self.validate_fields()?;
        // A simulated input names the app under test: its recordings are the ones Trail reports.
        let simulated =
            matches!(device_id.namespace(), DeviceNamespace::IosSimulator | DeviceNamespace::AndroidEmulator);
        if simulated && self.application_id.is_none() && self.source != "off" {
            return match previous_application_id {
                Some(previous) if self.source == "silence" => Ok(Self::of(&self.source, Some(previous))),
                _ => Err(invalid("applicationId", "Choose an app to track its microphone activity.")),
            };
        }
        Ok(self)
    }

    pub fn validate_application_id(id: &str) -> TrailResult<()> {
        let allowed = |byte: u8| byte.is_ascii_alphanumeric() || b".-_".contains(&byte);
        if id.is_empty() || id.len() > 255 || !id.bytes().all(allowed) {
            return Err(invalid("applicationId", "Enter a valid application ID."));
        }
        Ok(())
    }

    fn validate_fields(&self) -> TrailResult<()> {
        if let Some(id) = &self.application_id {
            Self::validate_application_id(id)?;
        }
        if self.source != "file" && (self.path.is_some() || self.r#loop.is_some()) {
            return Err(invalid("path", "Only a file source accepts a path or loop option."));
        }
        if self.source != "speech" && (self.text.is_some() || self.voice.is_some() || self.language.is_some()) {
            return Err(invalid("text", "Only a speech source accepts text, a voice or a language."));
        }
        if self.source != "host" && self.input.is_some() {
            return Err(invalid("input", "Only a host source accepts an input."));
        }
        if let Some(input) = &self.input
            && (input.is_empty() || input.len() > 256 || input.chars().any(char::is_control))
        {
            return Err(invalid("input", "Choose one of the Mac's inputs from get_microphone."));
        }
        match self.source.as_str() {
            "file" => {
                let absolute = self.path.as_deref().is_some_and(|path| {
                    std::path::Path::new(path).is_absolute() && !path.contains('\0') && path.len() <= 4096
                });
                if !absolute {
                    return Err(invalid("path", "Provide an absolute path to an audio file on the host."));
                }
            }
            "speech" => {
                let Some(text) = self.text.as_deref().filter(|text| !text.trim().is_empty()) else {
                    return Err(invalid("text", "Enter the text to speak."));
                };
                if text.graphemes(true).count() > Self::SPEECH_LIMIT {
                    return Err(invalid("text", &format!("Limit speech to {} characters.", Self::SPEECH_LIMIT)));
                }
                for (field, value) in [("voice", &self.voice), ("language", &self.language)] {
                    if value.as_deref().is_some_and(|value| value.len() > 256 || value.trim().is_empty()) {
                        return Err(invalid(field, "Enter a valid speech voice or language identifier."));
                    }
                }
            }
            "silence" | "host" | "off" => {}
            _ => return Err(invalid("source", "Choose silence, host, file or speech, or turn simulation off.")),
        }
        Ok(())
    }
}

fn invalid(field: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", field)
}

/// One of the Mac's audio inputs, as macOS names it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct MicrophoneInput {
    pub id: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct MicrophoneState {
    pub device_id: String,
    pub supported_sources: Vec<String>,
    pub unsupported_reason: Option<String>,
    pub source: String,
    pub application_id: Option<String>,
    pub injecting: bool,
    /// Successfully finished recordings in the current app process, when observed.
    pub completed_recordings: Option<i64>,
    pub pending: bool,
    pub permission: String,
    pub history: Vec<MicrophoneEvent>,
    pub level: Option<f64>,
    /// The source the device plays, with its fields (text, file, input); absent when off.
    pub selection: Option<MicrophoneSelection>,
    /// Seconds of audio a file or speech source plays at each recording, its first silence
    /// included.
    pub audio_duration: Option<f64>,
    /// The Mac's inputs a host source can play, when the device offers it.
    pub inputs: Vec<MicrophoneInput>,
    /// The input the Mac uses by default, among `inputs`.
    pub default_input: Option<String>,
}

impl MicrophoneState {
    pub fn require_support(&self) -> TrailResult<()> {
        match &self.unsupported_reason {
            Some(reason) => Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Microphone simulation is unavailable on this device.",
            )
            .detail("reason", reason.as_str())),
            None => Ok(()),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum MicrophoneProviderEvent {
    /// The audio a file or speech source plays at each recording is ready: its length in seconds.
    Prepared {
        duration: f64,
    },
    Started,
    Paused,
    Resumed,
    Level(f64),
    /// Native stream activity does not establish the duration of a recording.
    Finished {
        duration: Option<f64>,
    },
    /// The source stopped playing, and the provider still routes the device to it (silence).
    Failed,
    /// Someone else chose the device's input: the provider gave the route back and holds nothing.
    Released,
}

pub type MicrophoneEventSink = Arc<dyn Fn(MicrophoneProviderEvent) + Send + Sync>;

/// What plays a device's microphone.
#[async_trait]
pub trait MicrophoneProvider: Send + Sync {
    /// The Mac's microphone authorization. These reads must never request microphone access.
    fn permission(&self) -> String;

    /// The authorization that applies to `device_id`.
    fn permission_for(&self, _device_id: &DeviceId) -> String {
        self.permission()
    }

    fn supported_sources(&self, device_id: &DeviceId) -> Vec<String>;

    /// Why `device_id` offers no source when the provider knows better than its kind of device
    /// (`driverRequired`: Trail Microphone is not installed).
    fn unsupported_reason(&self, _device_id: &DeviceId) -> Option<String> {
        None
    }

    /// The Mac's inputs a host source can play.
    fn host_inputs(&self) -> Vec<MicrophoneInput> {
        Vec::new()
    }

    fn default_host_input(&self) -> Option<String> {
        None
    }

    /// Signals each change of `host_inputs` or `default_host_input` (an input plugged in or out).
    fn host_input_changes(&self) -> Option<EventStream<()>> {
        None
    }

    /// Opens one of the Mac's inputs (none: its default one) only to measure it; nothing when the
    /// provider has none. Never asks for access: it fails when access was not granted.
    fn monitor_host_input(
        &self,
        _input: Option<&str>,
        _on_level: Arc<dyn Fn(f64) + Send + Sync>,
        _on_failure: Arc<dyn Fn() + Send + Sync>,
    ) -> TrailResult<Option<Box<dyn HostMicrophoneRecording>>> {
        Ok(None)
    }

    /// Replaces the source only on success, and gives up between two steps once `cancelled`.
    /// Reports events in capture order. A host selection can pause and resume within a recording
    /// and start a new recording after finishing. A failure ends the selection for every source.
    async fn set(
        &self,
        selection: &MicrophoneSelection,
        access: &DeviceSessionAccess,
        cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()>;

    /// Stops sending audio even if releasing the app fails. Keeps ownership on failure so a later
    /// stop can retry the release.
    async fn stop(&self, device_id: &DeviceId) -> TrailResult<()>;

    /// Releases obsolete resources after the device session itself has ended.
    async fn discard(&self, _device_id: &DeviceId) {}
}
