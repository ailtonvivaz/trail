//! The accessibility family's commands, cursor, speech and announcements.
//!
//! `ScreenReaderKind` and `ScreenReaderState` live in the runtime, which carries the state on
//! every input receipt.

use std::time::SystemTime;

use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{NormalizedPoint, ScreenReaderKind, ScreenReaderState, ScreenReaderVariant};

use crate::{NormalizedRect, dates, wire};

macro_rules! string_enum {
    ($(#[$meta:meta])* $name:ident { $($(#[$variant_meta:meta])* $variant:ident = $raw:literal,)+ }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
        pub enum $name {
            $($(#[$variant_meta])* #[serde(rename = $raw)] $variant,)+
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$variant),+];

            pub fn as_str(self) -> &'static str {
                match self {
                    $(Self::$variant => $raw),+
                }
            }

            pub fn from_raw(raw: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|value| value.as_str() == raw)
            }
        }
    };
}

string_enum! {
    /// Commands of the accessibility family: what a screen reader user does every day, run by the
    /// reader itself through a deterministic path. The person's own one-finger gestures on the
    /// mirror do not go through this family: they reach the reader as a finger.
    ///
    /// A device announces only the commands it can run (`ScreenReaderOperation::command`).
    ScreenReaderCommand {
        Next = "next",
        Previous = "previous",
        First = "first",
        Last = "last",
        Activate = "activate",
        LongPress = "longPress",
        /// Picks the next rotor option (iOS) or reading control (Android): headings, links,
        /// controls…
        RotorNext = "rotorNext",
        RotorPrevious = "rotorPrevious",
        /// Moves to the next item of the chosen option, or adjusts the value of a slider or
        /// picker.
        RotorDown = "rotorDown",
        RotorUp = "rotorUp",
        ScrollUp = "scrollUp",
        ScrollDown = "scrollDown",
        ScrollLeft = "scrollLeft",
        ScrollRight = "scrollRight",
        /// Goes back or dismisses an alert.
        Escape = "escape",
        /// The screen's main action (play/pause, answer a call).
        MagicTap = "magicTap",
    }
}

string_enum! {
    /// How a command was carried out. Reported so a person or agent can see which path ran and so
    /// tests can pin the choice; never an input.
    ScreenReaderCommandPath {
        /// The reader's own command interface (iOS VoiceOver SPI).
        ReaderCommand = "readerCommand",
        /// A keyboard shortcut of the reader: Android TalkBack with the AVD hardware keyboard,
        /// and VoiceOver on a physical iPhone/iPad through the Universal Control virtual
        /// keyboard.
        Keyboard = "keyboard",
        /// A physical one-finger gesture the reader recognizes.
        Gesture = "gesture",
        /// An accessibility action on the element (press, scroll, focus).
        AccessibilityAction = "accessibilityAction",
    }
}

string_enum! {
    /// What the reader did in answer to a command or a cursor move, as observed on the device. A
    /// receipt never claims more than this: `none` means neither the cursor nor the speech
    /// changed, which is what a gesture or shortcut the reader never received looks like (a
    /// Samsung phone fed through scrcpy), and also what `next` on the last element looks like.
    ScreenReaderCommandEffect {
        /// The cursor is on another element (speech may have come with it).
        FocusMoved = "focusMoved",
        /// Another screen or window came up (an activated item opened something).
        ScreenChanged = "screenChanged",
        /// The cursor stayed, but the reader spoke (an action, a reading control, a scroll).
        Spoke = "spoke",
        /// Nothing observable changed.
        None = "none",
    }
}

impl ScreenReaderCommandEffect {
    pub fn observed(focus_moved: bool, screen_changed: bool, spoke: bool) -> Self {
        if focus_moved {
            Self::FocusMoved
        } else if screen_changed {
            Self::ScreenChanged
        } else if spoke {
            Self::Spoke
        } else {
            Self::None
        }
    }
}

/// Where to move the reader's cursor.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "CursorTargetSource", into = "CursorTargetSource")]
pub enum ScreenReaderCursorTarget {
    /// An element of the accessibility tree, by the tree's own id.
    Element { id: String },
    /// A normalized point of the screen; the reader focuses what is under it.
    Point(NormalizedPoint),
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
enum CursorTargetSource {
    Element {
        #[serde(rename = "elementID")]
        element_id: String,
    },
    Point {
        #[serde(with = "wire::normalized_point")]
        point: NormalizedPoint,
    },
}

impl TryFrom<CursorTargetSource> for ScreenReaderCursorTarget {
    type Error = TrailError;

    fn try_from(source: CursorTargetSource) -> TrailResult<Self> {
        match source {
            CursorTargetSource::Element { element_id } if element_id.is_empty() => {
                Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "A screen reader cursor element id cannot be empty.",
                ))
            }
            CursorTargetSource::Element { element_id } => Ok(Self::Element { id: element_id }),
            CursorTargetSource::Point { point } => Ok(Self::Point(point)),
        }
    }
}

impl From<ScreenReaderCursorTarget> for CursorTargetSource {
    fn from(target: ScreenReaderCursorTarget) -> Self {
        match target {
            ScreenReaderCursorTarget::Element { id } => Self::Element { element_id: id },
            ScreenReaderCursorTarget::Point(point) => Self::Point { point },
        }
    }
}

/// The element the reader's cursor is on. A field the device does not report is omitted; Trail
/// never derives it from text.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenReaderCursor {
    /// Id of the same element in the accessibility tree.
    #[serde(rename = "elementID", skip_serializing_if = "Option::is_none")]
    pub element_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame: Option<NormalizedRect>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(rename = "applicationID", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    /// The rotor option the reader is on, read from the reader itself (iOS). `None` on Android:
    /// TalkBack does not report its reading control, only speaks it when it changes.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rotor: Option<String>,
}

/// A position in the device's speech stream. Reading "since" a mark returns only what came after
/// it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ScreenReaderSpeechMark {
    pub value: u64,
}

impl ScreenReaderSpeechMark {
    pub fn new(value: u64) -> Self {
        Self { value }
    }
}

string_enum! {
    /// Where one utterance came from.
    ScreenReaderUtteranceOrigin {
        /// The reader spoke the element its cursor moved to.
        Element = "element",
        /// The app asked to speak (an announcement).
        Announcement = "announcement",
        /// Anything else the reader said: rotor, scroll position, alerts.
        System = "system",
    }
}

/// One phrase the reader spoke. `origin` says where it came from when the device tells; the
/// reader's own log gives the order, Trail never guesses from the text.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenReaderUtterance {
    pub text: String,
    /// When the reader asked to say it.
    #[serde(with = "dates")]
    pub timestamp: SystemTime,
    pub mark: ScreenReaderSpeechMark,
    /// The reader's own id for one piece of feedback, shared by its phrases (an element's name
    /// and role; its hint is another piece). `None` when the reader does not give one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    /// True when the reader cut this phrase short for the next one (or dropped it before it
    /// began); `None` when the device does not tell or the phrase is still being said.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interrupted: Option<bool>,
    /// What the utterance came from; `None` when the device does not tell.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin: Option<ScreenReaderUtteranceOrigin>,
    /// When the voice began saying it; `None` when the device does not tell, it has not begun
    /// yet, or it was dropped before it began.
    #[serde(default, with = "dates::optional", skip_serializing_if = "Option::is_none")]
    pub started_at: Option<SystemTime>,
    /// When the voice stopped saying it, at its end or cut short; `None` when the device does not
    /// tell or it is still being said.
    #[serde(default, with = "dates::optional", skip_serializing_if = "Option::is_none")]
    pub ended_at: Option<SystemTime>,
}

impl ScreenReaderUtterance {
    pub fn new(text: impl Into<String>, timestamp: SystemTime, mark: ScreenReaderSpeechMark) -> Self {
        Self {
            text: text.into(),
            timestamp,
            mark,
            group: None,
            interrupted: None,
            origin: None,
            started_at: None,
            ended_at: None,
        }
    }

    /// True once the device has said everything it will about this phrase: it ended, or was
    /// dropped before it began. A device that tells nothing about timing never settles a phrase.
    pub fn is_settled(&self) -> bool {
        self.ended_at.is_some() || (self.interrupted == Some(true) && self.started_at.is_none())
    }
}

string_enum! {
    ApplicationAnnouncementKind {
        /// An element-less announcement (`announceForAccessibility`,
        /// `AccessibilityNotification.Announcement`).
        Announcement = "announcement",
        ScreenChanged = "screenChanged",
        LayoutChanged = "layoutChanged",
        /// A live region changed (Android).
        LiveRegion = "liveRegion",
        PaneTitle = "paneTitle",
    }
}

string_enum! {
    ApplicationAnnouncementPriority {
        Polite = "polite",
        Assertive = "assertive",
    }
}

/// Something the app asked the reader to say without moving the cursor.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplicationAnnouncement {
    pub text: String,
    pub kind: ApplicationAnnouncementKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub priority: Option<ApplicationAnnouncementPriority>,
    #[serde(rename = "applicationID", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(with = "dates")]
    pub timestamp: SystemTime,
    pub mark: ScreenReaderSpeechMark,
}

string_enum! {
    /// The scale a reader shows its speech rate in. Each reader keeps its own: converting between
    /// them is not faithful, so the value always travels in the reader's scale.
    ScreenReaderSpeechRateScale {
        /// VoiceOver: the position of its own slider, 0...100 (50 is the default). Not "2x
        /// faster".
        Percent = "percent",
        /// TalkBack: a multiplier of the normal rate (1 is normal).
        Multiplier = "multiplier",
    }
}

/// The reader's speech rate on the device, in the reader's own scale, with the range the reader
/// offers. Trail never writes outside `minimum...maximum`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenReaderSpeechRate {
    #[serde(serialize_with = "wire::number")]
    pub value: f64,
    pub scale: ScreenReaderSpeechRateScale,
    #[serde(serialize_with = "wire::number")]
    pub minimum: f64,
    #[serde(serialize_with = "wire::number")]
    pub maximum: f64,
    #[serde(serialize_with = "wire::number")]
    pub step: f64,
    #[serde(serialize_with = "wire::number")]
    pub default_value: f64,
}

impl ScreenReaderSpeechRate {
    /// The same rate description holding another value.
    pub fn with(&self, value: f64) -> Self {
        Self { value, ..*self }
    }

    /// Fails with `invalid_argument` when `value` is outside the range the reader offers.
    pub fn validate(&self, value: f64) -> TrailResult<()> {
        if value.is_finite() && value >= self.minimum && value <= self.maximum {
            return Ok(());
        }
        let format = |value: f64| format!("{value}");
        Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            format!(
                "The speech rate must be between {} and {} ({}) on this reader.",
                format(self.minimum),
                format(self.maximum),
                self.scale.as_str()
            ),
        )
        .detail("field", "speechRate")
        .detail("value", format(value))
        .detail("minimum", format(self.minimum))
        .detail("maximum", format(self.maximum))
        .detail("scale", self.scale.as_str()))
    }
}

/// Operation identifiers announced under `ToolCapabilityId::ScreenReader`. A command the device
/// cannot run is simply not announced.
pub struct ScreenReaderOperation;

impl ScreenReaderOperation {
    pub const STATE: &'static str = "state";
    pub const ENABLE: &'static str = "enable";
    pub const DISABLE: &'static str = "disable";
    pub const CURSOR_READ: &'static str = "cursor.read";
    pub const CURSOR_MOVE: &'static str = "cursor.move";
    pub const SPEECH_READ: &'static str = "speech.read";
    pub const SPEECH_STREAM: &'static str = "speech.stream";
    pub const ANNOUNCEMENTS_READ: &'static str = "announcements.read";
    /// Writes the reader's speech rate; announced only where the device can read and write it.
    pub const SPEECH_RATE_SET: &'static str = "speechRate.set";
    /// Shows or hides the reader's own caption panel; announced only where the device can.
    pub const CAPTION_PANEL_SET: &'static str = "captionPanel.set";

    pub fn command(command: ScreenReaderCommand) -> String {
        format!("command.{}", command.as_str())
    }

    /// The command an operation identifier names, or `None` when it names none.
    pub fn command_named(operation_id: &str) -> Option<ScreenReaderCommand> {
        ScreenReaderCommand::from_raw(operation_id.strip_prefix("command.")?)
    }
}

/// What a provider reports after a command or a cursor move.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenReaderCommandProviderPayload {
    pub path: ScreenReaderCommandPath,
    pub cursor: Option<ScreenReaderCursor>,
    pub utterances: Vec<ScreenReaderUtterance>,
    /// `None` when the device cannot observe the reader (no cursor nor speech source).
    pub effect: Option<ScreenReaderCommandEffect>,
}

/// A command or cursor move the reader has been sent, and the wait for what it then says. The
/// device takes the next action as soon as the command is sent: a person can swipe again while the
/// reader still speaks, and the reader stops for it. Only `receipt` waits for the speech.
pub struct ScreenReaderCommandDispatch {
    receipt: BoxFuture<'static, TrailResult<ScreenReaderCommandProviderPayload>>,
}

impl ScreenReaderCommandDispatch {
    pub fn new(
        receipt: impl Future<Output = TrailResult<ScreenReaderCommandProviderPayload>> + Send + 'static,
    ) -> Self {
        Self {
            receipt: Box::pin(receipt),
        }
    }

    /// A receipt known when the command was sent.
    pub fn sent(payload: ScreenReaderCommandProviderPayload) -> Self {
        Self::new(std::future::ready(Ok(payload)))
    }

    pub async fn receipt(self) -> TrailResult<ScreenReaderCommandProviderPayload> {
        self.receipt.await
    }
}

/// Speech or announcements read since a mark, with the mark to read from next time.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenReaderSpeechProviderPayload {
    pub utterances: Vec<ScreenReaderUtterance>,
    pub next: ScreenReaderSpeechMark,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ApplicationAnnouncementsProviderPayload {
    pub announcements: Vec<ApplicationAnnouncement>,
    pub next: ScreenReaderSpeechMark,
}

/// How the runtime's state is written in a result.
#[derive(Serialize, Deserialize)]
#[serde(remote = "ScreenReaderState", rename_all = "camelCase")]
struct StateWire {
    enabled: bool,
    reader: ScreenReaderKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    variant: Option<ScreenReaderVariant>,
    #[serde(skip_serializing_if = "Option::is_none")]
    installed_variants: Option<Vec<ScreenReaderVariant>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    touch_reaches_reader: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenReaderStateResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(with = "StateWire")]
    pub state: ScreenReaderState,
    /// The reader's speech rate; `None` where the device cannot read and write it. Read here, not
    /// in `state`: the state rides every input receipt and must stay a cheap read.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speech_rate: Option<ScreenReaderSpeechRate>,
    /// Whether the reader shows what it says in its own caption panel on the screen; `None` where
    /// the device cannot read and set it. Read here for the same reason as `speech_rate`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub caption_panel: Option<bool>,
}

/// Receipt of a command or a cursor move. `command` is `None` for a cursor move.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenReaderCommandResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<ScreenReaderCommand>,
    pub path: ScreenReaderCommandPath,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<ScreenReaderCursor>,
    pub utterances: Vec<ScreenReaderUtterance>,
    /// What the reader observably did; `None` when the device cannot tell.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effect: Option<ScreenReaderCommandEffect>,
    #[serde(serialize_with = "wire::number")]
    pub elapsed_milliseconds: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenReaderCursorResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    /// `None` when the reader is on but its cursor is on nothing the device reports.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<ScreenReaderCursor>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenReaderSpeechResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub utterances: Vec<ScreenReaderUtterance>,
    pub next: ScreenReaderSpeechMark,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ApplicationAnnouncementsResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub announcements: Vec<ApplicationAnnouncement>,
    pub next: ScreenReaderSpeechMark,
}
