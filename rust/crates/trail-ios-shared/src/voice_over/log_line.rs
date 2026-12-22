//! One line of the `vot` (VoiceOverTouch) process log (physical iPhone and iOS Simulator alike),
//! classified for the screen reader.
//!
//! Pure text parsing, no I/O. A line that carries a marker but does not parse is `Unrecognized`, so
//! a format change on a new iOS shows up instead of reading as silence.

use crate::text::trim_blanks;

/// A rectangle in screen points, as the log wrote it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct VoiceOverFrame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// Where VoiceOver put its cursor, read from a `Will set element:` line of the `vot` log.
#[derive(Debug, Clone, PartialEq)]
pub struct VoiceOverLogCursor {
    /// Text between the `<AXUIElement: …> } ` marker and the frame; `None` when empty.
    pub label: Option<String>,
    /// Screen points, from the last `{{x, y}, {w, h}}` of the line.
    pub frame: VoiceOverFrame,
    /// Token after the frame; `None` when absent.
    pub bundle_id: Option<String>,
}

/// What an app posted with `UIAccessibility.post(.announcement)`, read from a
/// `Received note: Announcement.` line of the `vot` log (VOTNotifications).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VoiceOverLogAnnouncement {
    pub text: String,
    /// The posting app's process id; `None` when the line has none.
    pub pid: Option<u32>,
    /// The posting app's process name; `None` when the line has none.
    pub process_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum VoiceOverLogLine {
    /// Non-empty `Action: '…'` parts of one output request, in order.
    Speech(Vec<String>),
    /// Only `Will set element:`; `Proposing current element:` is a proposal, not focus.
    Cursor(VoiceOverLogCursor),
    /// `Received note: Announcement.`: what an app asked VoiceOver to say, apart from element
    /// speech.
    Announcement(VoiceOverLogAnnouncement),
    /// `Run Item => Utterance [ id: X, …]`: the speech queue began saying the newest request (its
    /// behavior is `replace`, so an older request not yet begun was dropped). `None` when it has no
    /// id.
    SpeechStarted { utterance: Option<String> },
    /// `Completed utterance with id X`: the voice is done with that utterance. Said to its end, it
    /// is the only line that tells so; cut short, it comes after `SpeechStopped`.
    SpeechCompleted { utterance: String },
    /// `Stopping audio queue, canceling N pending buffers`: the voice was stopped; pending buffers
    /// left mean it was cut short. Speech said to its end does not log it.
    SpeechStopped { cut: bool },
    /// Has the marker but did not match: the format changed.
    Unrecognized { marker: &'static str },
}

const SPEECH_MARKER: &str = "OutputRequest:";
const REQUEST_TASK_MARKER: &str = "_AXMOutputRequestTask";
const ACTION_MARKER: &str = "Action: '";
const CURSOR_MARKER: &str = "Will set element:";
const NOTE_MARKER: &str = "VoiceOver Received note:";
const ANNOUNCEMENT_NOTE: &str = "VoiceOver Received note: Announcement.";
const SPEECH_STARTED_MARKER: &str = "Run Item => Utterance";
const SPEECH_COMPLETED_MARKER: &str = "Completed utterance with id";
const SPEECH_STOPPED_MARKER: &str = "Stopping audio queue";

impl VoiceOverLogLine {
    /// `None` = a line the reader does not use.
    pub fn parse(message: &str) -> Option<Self> {
        if message.starts_with(CURSOR_MARKER) {
            return Some(parse_cursor(message));
        }
        if message.starts_with(SPEECH_STARTED_MARKER) {
            return Some(Self::SpeechStarted { utterance: utterance_id(message) });
        }
        if let Some(rest) = message.strip_prefix(SPEECH_COMPLETED_MARKER) {
            let id = rest.trim();
            return Some(if id.is_empty() {
                Self::Unrecognized { marker: SPEECH_COMPLETED_MARKER }
            } else {
                Self::SpeechCompleted { utterance: id.to_owned() }
            });
        }
        if message.starts_with(SPEECH_STOPPED_MARKER) {
            return Some(parse_speech_stopped(message));
        }
        if message.starts_with(NOTE_MARKER) {
            return message.starts_with(ANNOUNCEMENT_NOTE).then(|| parse_announcement(message));
        }
        if message.contains(SPEECH_MARKER) && !message.contains(REQUEST_TASK_MARKER) {
            return Some(parse_speech(message));
        }
        None
    }
}

/// Each `Action: '<text>'` line is one part. The text may hold `'`, `,` and `:`, so it runs to the
/// last `'`.
fn parse_speech(message: &str) -> VoiceOverLogLine {
    let mut parts = Vec::new();
    let mut saw_action = false;
    for line in message.split('\n') {
        let Some(start) = line.find(ACTION_MARKER).map(|at| at + ACTION_MARKER.len()) else { continue };
        let Some(end) = line.rfind('\'').filter(|end| *end >= start) else { continue };
        saw_action = true;
        let text = &line[start..end];
        if !trim_blanks(text).is_empty() {
            parts.push(text.to_owned());
        }
    }
    if saw_action {
        VoiceOverLogLine::Speech(parts)
    } else {
        VoiceOverLogLine::Unrecognized { marker: "OutputRequest" }
    }
}

/// The `<id>` of `Utterance [ id: <id>, …]`.
fn utterance_id(message: &str) -> Option<String> {
    let (_, after) = message.split_once("[ id: ")?;
    let (id, _) = after.split_once(',')?;
    (!id.is_empty()).then(|| id.to_owned())
}

/// `Stopping audio queue, canceling <N> pending buffers`.
fn parse_speech_stopped(message: &str) -> VoiceOverLogLine {
    let mut words = message.split(' ').filter(|word| !word.is_empty());
    let pending = words.find(|word| *word == "canceling").and_then(|_| words.next()?.parse::<i64>().ok());
    match pending {
        Some(pending) => VoiceOverLogLine::SpeechStopped { cut: pending > 0 },
        None => VoiceOverLogLine::Unrecognized { marker: SPEECH_STOPPED_MARKER },
    }
}

/// `data = "<text>";`, `pid = N;` and `processName = "<name>";` of the note's dictionary. `<null>`
/// or no data is unrecognized: the note carries no text to say.
fn parse_announcement(message: &str) -> VoiceOverLogLine {
    let Some(text) = quoted_value("data", message).filter(|text| text != "<null>") else {
        return VoiceOverLogLine::Unrecognized { marker: "Announcement" };
    };
    let pid = message
        .split('\n')
        .find_map(|line| trim_blanks(line).strip_prefix("pid = ")?.strip_suffix(';'))
        .and_then(|pid| pid.parse().ok());
    VoiceOverLogLine::Announcement(VoiceOverLogAnnouncement {
        text,
        pid,
        process_name: quoted_value("processName", message),
    })
}

/// The unescaped value of `<key> = "<value>";` (`\"` and `\\` unescaped; the text may span lines);
/// `None` when absent or unterminated. The key must start a line, so a text that holds `data = "`
/// is never read as the key.
fn quoted_value(key: &str, message: &str) -> Option<String> {
    let prefix = format!("{key} = \"");
    let (found, _) = message.match_indices(&prefix).find(|(found, _)| {
        let line_start = message[..*found].rfind('\n').map_or(0, |newline| newline + 1);
        message[line_start..*found].chars().all(|character| character == ' ' || character == '\t')
    })?;
    let mut value = String::new();
    let mut escaped = false;
    for character in message[found + prefix.len()..].chars() {
        if escaped {
            value.push(character);
            escaped = false;
        } else if character == '\\' {
            escaped = true;
        } else if character == '"' {
            return Some(value);
        } else {
            value.push(character);
        }
    }
    None
}

fn parse_cursor(message: &str) -> VoiceOverLogLine {
    let Some((frame, start, end)) = last_frame(message) else {
        return VoiceOverLogLine::Unrecognized { marker: "Will set element" };
    };
    let mut label_start = CURSOR_MARKER.len();
    if let Some(element) = message.find("<AXUIElement:") {
        let after = element + "<AXUIElement:".len();
        if let Some(close) = message[after..].find("} ") {
            label_start = after + close + "} ".len();
        }
    }
    let label = message.get(label_start..start).map(trim_blanks).filter(|label| !label.is_empty());
    let tail = message[end..].trim();
    VoiceOverLogLine::Cursor(VoiceOverLogCursor {
        label: label.map(str::to_owned),
        frame,
        bundle_id: (!tail.is_empty()).then(|| tail.to_owned()),
    })
}

/// The last `{{x, y}, {w, h}}` of the line and where it starts and ends; a label may hold braces,
/// so scan from the end.
fn last_frame(message: &str) -> Option<(VoiceOverFrame, usize, usize)> {
    let mut search_end = message.len();
    while let Some(open) = message[..search_end].rfind("{{") {
        let inner_start = open + 2;
        if let Some(close) = message[inner_start..].find("}}").map(|close| inner_start + close) {
            let halves: Vec<&str> = message[inner_start..close].split("}, {").collect();
            if let [origin, size] = halves[..]
                && let (Some((x, y)), Some((width, height))) = (pair(origin), pair(size))
            {
                return Some((VoiceOverFrame { x, y, width, height }, open, close + 2));
            }
        }
        search_end = open;
    }
    None
}

fn pair(text: &str) -> Option<(f64, f64)> {
    let (first, second) = text.split_once(',')?;
    Some((trim_blanks(first).parse().ok()?, trim_blanks(second).parse().ok()?))
}
