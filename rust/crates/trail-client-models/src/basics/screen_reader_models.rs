//! The device's screen reader: its state, commands, cursor, speech and announcements.

use serde::{Deserialize, Serialize};

use super::{NormalizedPoint, ResponseMetadata, Timestamp};

crate::wire_enum! {
    /// The target's reader is VoiceOver, TalkBack or an app-scoped simulation.
    ScreenReaderKind {
        VoiceOver => "voiceOver",
        TalkBack => "talkBack",
        Simulated => "simulated",
    }
}

crate::wire_enum! {
    /// A build of the reader: Google's TalkBack or Samsung's own (One UI).
    ScreenReaderVariant {
        Google => "google",
        Samsung => "samsung",
    }
}

/// Whether the device's screen reader is on. Carried by the device list, the Perception snapshot
/// and every input and scroll receipt, so an agent never finds it out by trying.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenReaderState {
    pub enabled: bool,
    pub reader: ScreenReaderKind,
    /// Which build of the reader: the one that is on, or, while off, the one turning it on would
    /// use. Absent where the platform has only one (VoiceOver).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub variant: Option<ScreenReaderVariant>,
    /// Every build of the reader the device has. Absent where the platform has only one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub installed_variants: Option<Vec<ScreenReaderVariant>>,
    /// False when touches go straight to the app while the reader is on, as on
    /// app instances and physical iPhones on iOS 26. Absent elsewhere.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub touch_reaches_reader: Option<bool>,
}

impl ScreenReaderState {
    pub fn new(enabled: bool, reader: ScreenReaderKind) -> Self {
        Self { enabled, reader, variant: None, installed_variants: None, touch_reaches_reader: None }
    }

    /// The reader's name for a person: "VoiceOver", "TalkBack", "TalkBack (Samsung)".
    pub fn display_name(&self) -> &'static str {
        match (self.reader, self.variant) {
            (ScreenReaderKind::VoiceOver, _) => "VoiceOver",
            (ScreenReaderKind::TalkBack, Some(ScreenReaderVariant::Samsung)) => "TalkBack (Samsung)",
            (ScreenReaderKind::TalkBack, _) => "TalkBack",
            (ScreenReaderKind::Simulated, _) => "Simulated screen reader",
        }
    }

    /// The notice an input result carries when the reader is on but a touch reaches the app, not the
    /// reader (a physical iPhone on iOS 26). `drive_with` names the command that drives the reader on
    /// the calling surface (CLI or MCP).
    pub fn touch_bypass_notice(&self, drive_with: &str) -> Option<String> {
        if !self.enabled || self.touch_reaches_reader != Some(false) {
            return None;
        }
        if self.reader == ScreenReaderKind::Simulated {
            return Some(format!(
                "This touch went directly to the app. Control the simulated screen reader with {drive_with}."
            ));
        }
        Some(format!(
            "VoiceOver is on, but on iOS 26 Trail's touches reach the app, not VoiceOver: this acted on the app \
             directly. To drive VoiceOver use {drive_with}."
        ))
    }

    /// One line for the CLI and the MCP: "TalkBack (Samsung) on", plus every installed build when
    /// the device has more than one.
    pub fn summary(&self) -> String {
        let mut line = format!("{} {}", self.display_name(), if self.enabled { "on" } else { "off" });
        if let Some(installed) = &self.installed_variants
            && installed.len() > 1
        {
            let names: Vec<&str> = installed.iter().map(ScreenReaderVariant::as_str).collect();
            line.push_str(&format!(" (installed: {})", names.join(", ")));
        }
        line
    }
}

crate::wire_enum! {
    /// The reader state an action needs (`expectScreenReader`). A different state fails with
    /// `screen_reader_state_mismatch` before anything runs.
    ScreenReaderExpectation {
        On => "on",
        Off => "off",
    }
}

crate::wire_enum! {
    /// Commands of the reader's family. A device announces only what it runs (`trail tools`,
    /// operation `command.<name>`).
    ScreenReaderCommand {
        Next => "next",
        Previous => "previous",
        First => "first",
        Last => "last",
        Activate => "activate",
        LongPress => "longPress",
        RotorNext => "rotorNext",
        RotorPrevious => "rotorPrevious",
        RotorDown => "rotorDown",
        RotorUp => "rotorUp",
        ScrollUp => "scrollUp",
        ScrollDown => "scrollDown",
        ScrollLeft => "scrollLeft",
        ScrollRight => "scrollRight",
        Escape => "escape",
        MagicTap => "magicTap",
    }
}

crate::wire_enum! {
    /// How a command was carried out.
    ScreenReaderCommandPath {
        ReaderCommand => "readerCommand",
        Keyboard => "keyboard",
        Gesture => "gesture",
        AccessibilityAction => "accessibilityAction",
    }
}

/// Where to move the reader's cursor: an element (the accessibility tree's `e<n>` id or an
/// accessibility identifier) or a normalized point.
#[derive(Debug, Clone, PartialEq)]
pub enum ScreenReaderCursorTarget {
    Element { id: String },
    Point(NormalizedPoint),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenReaderCursorFrame {
    #[serde(serialize_with = "crate::numbers")]
    pub x: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub y: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub width: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub height: f64,
}

/// The element under the reader's focus. A field the device does not report is absent.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenReaderCursor {
    #[serde(rename = "elementId", skip_serializing_if = "Option::is_none")]
    pub element_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame: Option<ScreenReaderCursorFrame>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    /// The rotor option the reader is on (iOS); absent on Android, whose TalkBack does not report
    /// it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rotor: Option<String>,
}

crate::wire_enum! {
    /// Where one utterance came from.
    ScreenReaderUtteranceOrigin {
        // The reader spoke the element its cursor moved to.
        Element => "element",
        // The app asked to speak (an announcement).
        Announcement => "announcement",
        // Anything else the reader said: rotor, scroll position, alerts.
        System => "system",
    }
}

/// One phrase the reader spoke; `origin` says where it came from when the device tells.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenReaderUtterance {
    pub text: String,
    pub timestamp: Timestamp,
    pub mark: u64,
    /// The reader's id for one piece of feedback, shared by its phrases; absent when it gives none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interrupted: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin: Option<ScreenReaderUtteranceOrigin>,
    /// When the voice began saying it; absent when the device does not tell or it has not begun.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub started_at: Option<Timestamp>,
    /// When the voice stopped saying it, at its end or cut short; absent while it is said or untold.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ended_at: Option<Timestamp>,
}

impl ScreenReaderUtterance {
    /// One phrase as the CLI and the MCP summaries print it: the text, then its origin when the
    /// device tells.
    pub fn summary_text(&self) -> String {
        match self.origin {
            Some(origin) => format!("{} ({})", self.text, origin.as_str()),
            None => self.text.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationAnnouncement {
    pub text: String,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub priority: Option<String>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub timestamp: Timestamp,
    pub mark: u64,
}

crate::wire_enum! {
    /// The scale a reader shows its speech rate in; each reader keeps its own.
    ScreenReaderSpeechRateScale {
        // VoiceOver: its own slider position, 0...100 (50 is the default).
        Percent => "percent",
        // TalkBack: a multiple of the normal rate (1 is normal).
        Multiplier => "multiplier",
    }
}

/// The reader's speech rate on the device, in the reader's own scale.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenReaderSpeechRate {
    #[serde(serialize_with = "crate::numbers")]
    pub value: f64,
    pub scale: ScreenReaderSpeechRateScale,
    #[serde(serialize_with = "crate::numbers")]
    pub minimum: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub maximum: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub step: f64,
    #[serde(serialize_with = "crate::numbers")]
    pub default_value: f64,
}

impl ScreenReaderSpeechRate {
    /// The same description holding another value (for the range's ends).
    pub fn with(&self, value: f64) -> Self {
        Self { value, ..self.clone() }
    }

    /// The value as the reader shows it: "50%" on VoiceOver, "1.00×" on TalkBack. Locale-free:
    /// the CLI and the MCP print it as data.
    pub fn summary(&self) -> String {
        match self.scale {
            ScreenReaderSpeechRateScale::Percent => format!("{}%", self.value.round() as i64),
            ScreenReaderSpeechRateScale::Multiplier => format!("{:.2}×", self.value),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenReaderStateResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub state: ScreenReaderState,
    /// The reader's speech rate; absent where the device cannot read and set it.
    #[serde(rename = "speechRate", skip_serializing_if = "Option::is_none")]
    pub speech_rate: Option<ScreenReaderSpeechRate>,
    /// Whether the reader shows what it says in its own caption panel on the screen; absent where
    /// the device cannot read and set it.
    #[serde(rename = "captionPanel", skip_serializing_if = "Option::is_none")]
    pub caption_panel: Option<bool>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    /// What the reader observably did in answer to a command or a cursor move.
    ScreenReaderCommandEffect {
        FocusMoved => "focusMoved",
        ScreenChanged => "screenChanged",
        Spoke => "spoke",
        None => "none",
    }
}

/// Receipt of a command or a cursor move (`command` absent).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenReaderCommandResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<ScreenReaderCommand>,
    pub path: ScreenReaderCommandPath,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<ScreenReaderCursor>,
    pub utterances: Vec<ScreenReaderUtterance>,
    /// What the reader observably did; absent when the device cannot tell. `none` = neither the
    /// cursor nor the speech changed: the reader may not have received the command.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effect: Option<ScreenReaderCommandEffect>,
    #[serde(rename = "elapsedMs", serialize_with = "crate::numbers")]
    pub elapsed_milliseconds: f64,
    pub metadata: ResponseMetadata,
}

impl ScreenReaderCommandResult {
    /// The warning the CLI and the MCP print with a receipt whose reader did not react.
    pub fn no_effect_warning(&self) -> Option<&'static str> {
        (self.effect == Some(ScreenReaderCommandEffect::None)).then_some(
            "The screen reader did not react: the cursor did not move and nothing was said. \
             Unless the cursor was already at the end, the reader may not have received the command.",
        )
    }
}

crate::wire_enum! {
    ScreenReaderReadKind {
        Cursor => "cursor",
        Speech => "speech",
        Announcements => "announcements",
    }
}

/// The cursor, the speech or the announcements since a mark; read again from `next`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenReaderReadResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub read: ScreenReaderReadKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<ScreenReaderCursor>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub utterances: Option<Vec<ScreenReaderUtterance>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub announcements: Option<Vec<ApplicationAnnouncement>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next: Option<u64>,
    pub metadata: ResponseMetadata,
}
