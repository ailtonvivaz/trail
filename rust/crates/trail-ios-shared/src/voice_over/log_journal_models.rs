use std::time::SystemTime;

use async_trait::async_trait;

use super::VoiceOverFrame;

/// Where one speech request came from, from the order of the `vot` log (never from comparing
/// texts).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum VoiceOverOrigin {
    /// VoiceOver spoke the element its cursor moved to.
    Element,
    /// An app announcement note arrived just before the speech.
    Announcement,
    /// Anything else: rotor, scroll position, alerts.
    #[default]
    System,
}

/// One phrase VoiceOver said. One utterance is several phrases that share a `request`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VoiceOverPhrase {
    pub text: String,
    pub time: SystemTime,
    pub mark: u64,
    /// The journal's own sequence number of the speech request (the device's `req:[0x…]` address is
    /// reused).
    pub request: u64,
    /// Shared by every phrase of one request.
    pub origin: VoiceOverOrigin,
    /// When the voice began saying the request; `None` until it does, or when it was dropped first.
    pub started_at: Option<SystemTime>,
    /// When the voice stopped saying the request; `None` while it is said, or when it never began.
    pub ended_at: Option<SystemTime>,
    /// True when the voice was cut short or the request dropped before it began; false when said to
    /// its end; `None` while unknown.
    pub interrupted: Option<bool>,
}

impl VoiceOverPhrase {
    /// A phrase of the reader's own, not yet said.
    pub fn new(text: impl Into<String>, time: SystemTime, mark: u64, request: u64) -> Self {
        Self {
            text: text.into(),
            time,
            mark,
            request,
            origin: VoiceOverOrigin::System,
            started_at: None,
            ended_at: None,
            interrupted: None,
        }
    }
}

/// The element VoiceOver focused last, from a `Will set element:` line.
#[derive(Debug, Clone, PartialEq)]
pub struct VoiceOverCursor {
    pub label: Option<String>,
    pub frame: VoiceOverFrame,
    pub bundle_id: Option<String>,
    pub time: SystemTime,
}

/// One app announcement (`UIAccessibility.post(.announcement)`), apart from element speech: its own
/// mark and ring.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VoiceOverAnnouncement {
    pub text: String,
    pub time: SystemTime,
    pub mark: u64,
    /// The posting app's process id and name, as the `vot` log gave them (the simulator's note has
    /// no name).
    pub pid: Option<u32>,
    pub process_name: Option<String>,
}

/// One message of the `vot` process log with the time the system logged it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VoiceOverLogEntry {
    pub message: String,
    pub time: SystemTime,
}

impl VoiceOverLogEntry {
    pub fn new(message: impl Into<String>, time: SystemTime) -> Self {
        Self { message: message.into(), time }
    }
}

/// Reads what VoiceOver said, as the shared journal keeps it: the seam the receipt wait and the
/// providers use.
#[async_trait]
pub trait VoiceOverSpeechReading: Send + Sync {
    /// The phrases with a mark above `mark` (all kept ones for `None`) and the mark to read from
    /// next.
    async fn speech(&self, mark: Option<u64>) -> (Vec<VoiceOverPhrase>, u64);
}
