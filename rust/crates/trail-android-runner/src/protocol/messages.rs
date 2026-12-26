//! Message names and limits.

/// Canonical message names.
pub mod message_type {
    pub const HANDSHAKE: &str = "runner.handshake";
    pub const ACCEPTED: &str = "runner.accepted";
    pub const PING: &str = "runner.ping";
    pub const PONG: &str = "runner.pong";
    pub const SHUTDOWN: &str = "runner.shutdown";
    pub const CLOSING: &str = "runner.closing";
    pub const SCREEN_GET: &str = "runner.screen.get";
    pub const SCREEN: &str = "runner.screen";
    pub const PERCEPTION_SNAPSHOT: &str = "runner.perception.snapshot";
    pub const PERCEPTION_SNAPSHOT_RESULT: &str = "runner.perception.snapshot-result";
    pub const ACCESSIBILITY_TREE: &str = "runner.accessibility.tree";
    pub const ACCESSIBILITY_TREE_RESULT: &str = "runner.accessibility.tree-result";
    pub const ACCESSIBILITY_HIT_TEST: &str = "runner.accessibility.hit-test";
    pub const ACCESSIBILITY_HIT_TEST_RESULT: &str = "runner.accessibility.hit-test-result";
    pub const SCREEN_READER_EVENTS: &str = "runner.screen-reader.events";
    pub const SCREEN_READER_EVENTS_RESULT: &str = "runner.screen-reader.events-result";
    pub const SCREEN_READER_FOCUS: &str = "runner.screen-reader.focus";
    pub const SCREEN_READER_FOCUS_RESULT: &str = "runner.screen-reader.focus-result";
    pub const CLIPBOARD_SUPPORT: &str = "runner.clipboard.support";
    pub const CLIPBOARD_SUPPORT_RESULT: &str = "runner.clipboard.support-result";
    pub const CLIPBOARD_READ: &str = "runner.clipboard.read";
    pub const CLIPBOARD_READ_RESULT: &str = "runner.clipboard.read-result";
    pub const CLIPBOARD_WRITE: &str = "runner.clipboard.write";
    pub const CLIPBOARD_WRITE_RESULT: &str = "runner.clipboard.write-result";
    /// System locale list through the shell bridge.
    pub const REGIONAL_LOCALES_READ: &str = "runner.regional.locales.read";
    pub const REGIONAL_LOCALES_READ_RESULT: &str = "runner.regional.locales.read-result";
    pub const REGIONAL_LOCALES_WRITE: &str = "runner.regional.locales.write";
    pub const REGIONAL_LOCALES_WRITE_RESULT: &str = "runner.regional.locales.write-result";
    /// Languages and time zones the device offers in Settings.
    pub const REGIONAL_SUPPORTED_READ: &str = "runner.regional.supported.read";
    pub const REGIONAL_SUPPORTED_READ_RESULT: &str = "runner.regional.supported.read-result";
    /// Play Services fused provider in mock mode, fed by the Runner.
    pub const LOCATION_FUSED_MOCK_SET: &str = "runner.location.fused-mock.set";
    pub const LOCATION_FUSED_MOCK_SET_RESULT: &str = "runner.location.fused-mock.set-result";
    pub const LOCATION_FUSED_MOCK_CLEAR: &str = "runner.location.fused-mock.clear";
    pub const LOCATION_FUSED_MOCK_CLEAR_RESULT: &str = "runner.location.fused-mock.clear-result";
    /// The Runner as the device's microphone (a loop-back audio policy), fed with the host's audio.
    pub const MICROPHONE_SET: &str = "runner.microphone.set";
    pub const MICROPHONE_SET_RESULT: &str = "runner.microphone.set-result";
    pub const MICROPHONE_AUDIO: &str = "runner.microphone.audio";
    pub const MICROPHONE_AUDIO_RESULT: &str = "runner.microphone.audio-result";
    pub const MICROPHONE_STREAM: &str = "runner.microphone.stream";
    pub const MICROPHONE_STREAM_RESULT: &str = "runner.microphone.stream-result";
    pub const MICROPHONE_CLEAR: &str = "runner.microphone.clear";
    pub const MICROPHONE_CLEAR_RESULT: &str = "runner.microphone.clear-result";
    /// Text spoken by the device's own voice into audio nobody hears.
    pub const SPEECH_START: &str = "runner.speech.start";
    pub const SPEECH_STARTED: &str = "runner.speech.started";
    pub const SPEECH_READ: &str = "runner.speech.read";
    pub const SPEECH_READ_RESULT: &str = "runner.speech.read-result";
    pub const MICROPHONE_STATE: &str = "runner.microphone.state";
    pub const MICROPHONE_STATE_RESULT: &str = "runner.microphone.state-result";
    // The pushes and their subscribes: `AndroidRunnerPush`.
    pub const ACTION_PERFORM: &str = "runner.action.perform";
    pub const ACTION_PERFORMED: &str = "runner.action.performed";
    pub const POINTER_PERFORM: &str = "runner.pointer.perform";
    pub const POINTER_PERFORMED: &str = "runner.pointer.performed";
    pub const ERROR: &str = "runner.error";
}

/// The Runner's unsolicited pushes. Each starts with its own subscribe and carries no value:
/// "read again".
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidRunnerPush {
    UiChanged,
    PermissionsChanged,
    PackagesChanged,
    RegionalChanged,
    SettingsChanged,
    HingeChanged,
    LocationChanged,
    ScreenReaderChanged,
    MicrophoneChanged,
}

impl AndroidRunnerPush {
    pub const ALL: [Self; 9] = [
        Self::UiChanged,
        Self::PermissionsChanged,
        Self::PackagesChanged,
        Self::RegionalChanged,
        Self::SettingsChanged,
        Self::HingeChanged,
        Self::LocationChanged,
        Self::ScreenReaderChanged,
        Self::MicrophoneChanged,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::UiChanged => "ui",
            Self::PermissionsChanged => "permissions",
            Self::PackagesChanged => "packages",
            Self::RegionalChanged => "regional",
            Self::SettingsChanged => "settings",
            Self::HingeChanged => "hinge",
            Self::LocationChanged => "location",
            Self::ScreenReaderChanged => "screen-reader",
            Self::MicrophoneChanged => "microphone",
        }
    }

    /// The request that starts this push.
    pub fn request_type(self) -> String {
        format!("runner.{}.subscribe", self.as_str())
    }

    /// The answer to the subscribe.
    pub fn answer_type(self) -> String {
        format!("runner.{}.subscribed", self.as_str())
    }

    /// The type of the push itself.
    pub fn changed_type(self) -> String {
        format!("runner.{}.changed", self.as_str())
    }
}
