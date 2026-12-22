//! The one compact rendering of a snapshot, shared by the CLI and the MCP server.

use super::support::{is_blank_scalar, is_control_scalar};
use super::{PerceptionElement, PerceptionOffscreenHint, PerceptionReadiness, PerceptionSnapshot};

crate::wire_enum! {
    /// How a perception snapshot is handed to an agent or a person.
    ///
    /// `compact` is one line per element plus a few state fields; `full` is the snapshot JSON.
    PerceptionFormat {
        Compact => "compact",
        Full => "full",
    }
}

/// Lines, in order: one per element (`e12 button "Fazer log-in" #login [disabled]`; a system surface
/// over the app is a `window [system com.apple.springboard]` line followed by its elements), then one
/// per off-screen side (`[off-screen below] 3: "a", "b", +1`).
///
/// `eN` names element `node-N` of the snapshot: a handle to read by, not a target. Act with the
/// quoted text (`value`) or the `#identifier`.
pub struct PerceptionCompactRenderer;

impl PerceptionCompactRenderer {
    pub fn lines(snapshot: &PerceptionSnapshot) -> Vec<String> {
        snapshot
            .elements
            .iter()
            .map(Self::element_line)
            .chain(
                snapshot
                    .offscreen
                    .iter()
                    .flatten()
                    .map(Self::offscreen_line),
            )
            .collect()
    }

    /// State in one line:
    /// `com.app · foreground · talkBack on · loading · keyboard shown · truncated (element_budget; 12 omitted)`.
    pub fn header(snapshot: &PerceptionSnapshot) -> String {
        let mut parts = vec![snapshot.application_id.clone()];
        if let Some(presence) = snapshot.presence {
            parts.push(presence.as_str().to_owned());
        }
        if let Some(reader) = &snapshot.screen_reader
            && reader.enabled
        {
            parts.push(format!("{} on", reader.reader.as_str()));
        }
        if let Some(readiness) = snapshot.readiness
            && readiness != PerceptionReadiness::Ready
        {
            parts.push(readiness.as_str().to_owned());
        }
        if snapshot.keyboard_visible == Some(true) {
            parts.push("keyboard shown".to_owned());
        }
        if snapshot.truncated {
            let mut detail = Vec::new();
            if let Some(reason) = &snapshot.truncation_reason {
                detail.push(reason.clone());
            }
            if snapshot.omitted_element_count > 0 {
                detail.push(format!("{} omitted", snapshot.omitted_element_count));
            }
            parts.push(if detail.is_empty() {
                "truncated".to_owned()
            } else {
                format!("truncated ({})", detail.join("; "))
            });
        }
        parts.join(" · ")
    }

    /// The tool result's text when the structure carries the screen: who, state and size only, so a
    /// client that shows the model both never pays for the screen twice.
    pub fn summary(snapshot: &PerceptionSnapshot) -> String {
        let count = snapshot.elements.len();
        format!(
            "{} · {count} element{}",
            Self::header(snapshot),
            if count == 1 { "" } else { "s" }
        )
    }

    /// The header and the lines, for a person reading a terminal.
    pub fn text(snapshot: &PerceptionSnapshot) -> String {
        let mut lines = vec![Self::header(snapshot)];
        lines.extend(Self::lines(snapshot));
        lines.join("\n")
    }

    pub fn element_line(element: &PerceptionElement) -> String {
        let mut line = format!(
            "{} {}",
            Self::handle(&element.element_id),
            element.role.as_str()
        );
        let candidates = [
            &element.label,
            &element.title,
            &element.value,
            &element.placeholder,
        ];
        let shown = candidates
            .iter()
            .position(|candidate| non_blank(candidate).is_some());
        if let Some(text) = shown.and_then(|index| non_blank(candidates[index])) {
            line.push_str(&format!(" {}", Self::quoted(text)));
        }
        if let Some(identifier) = non_blank(&element.accessibility_identifier) {
            line.push_str(&format!(" #{}", Self::bare(identifier)));
        }
        // A field shows its value after its name; an empty field shows its hint.
        match non_blank(&element.value) {
            Some(value) if shown != Some(2) => {
                line.push_str(&format!(" = {}", Self::quoted(value)));
            }
            _ => {
                if shown != Some(3)
                    && shown != Some(2)
                    && let Some(placeholder) = non_blank(&element.placeholder)
                {
                    line.push_str(&format!(" ({})", Self::quoted(placeholder)));
                }
            }
        }
        line.push_str(&Self::flags(element));
        line
    }

    pub fn flags(element: &PerceptionElement) -> String {
        let mut flags: Vec<String> = Vec::new();
        if let Some(owner) = non_blank(&element.system_owner) {
            flags.push(format!("system {}", Self::bare(owner)));
        }
        if !element.enabled {
            flags.push("disabled".to_owned());
        }
        if element.focused == Some(true) {
            flags.push("focused".to_owned());
        }
        if element.selected == Some(true) {
            flags.push("selected".to_owned());
        }
        if element.checkable == Some(true)
            && let Some(checked) = element.checked
        {
            flags.push(if checked { "checked" } else { "unchecked" }.to_owned());
        }
        if element.heading == Some(true) {
            flags.push("heading".to_owned());
        }
        // Whether a tap would reach it now: past the viewport (scroll first) or under something.
        if let Some(side) = element.offscreen {
            flags.push(format!("off-screen {}", side.as_str()));
        }
        if let Some(cover) = non_blank(&element.covered_by) {
            flags.push(format!("covered by {}", Self::bare(cover)));
        }
        // A scrollable container says where it can still go (Android reports it; iOS only says it
        // scrolls).
        if element.scrollable == Some(true) {
            flags.push("scrollable".to_owned());
            if element.can_scroll_backward == Some(false) {
                flags.push("at start".to_owned());
            }
            if element.can_scroll_forward == Some(false) {
                flags.push("at end".to_owned());
            }
        }
        flags.iter().map(|flag| format!(" [{flag}]")).collect()
    }

    pub fn offscreen_line(hint: &PerceptionOffscreenHint) -> String {
        let shown = hint
            .labels
            .iter()
            .map(|label| Self::quoted(label))
            .collect::<Vec<_>>()
            .join(", ");
        let side = hint.side.as_str();
        if shown.is_empty() {
            return format!("[off-screen {side}] {}", hint.count);
        }
        let labels = hint.labels.len() as i64;
        let more = if hint.count > labels {
            format!(", +{}", hint.count - labels)
        } else {
            String::new()
        };
        format!("[off-screen {side}] {}: {shown}{more}", hint.count)
    }

    /// `node-12` → `e12`; anything else stays as it is.
    pub fn handle(element_id: &str) -> String {
        match element_id.strip_prefix("node-") {
            Some(number) => format!("e{number}"),
            None => element_id.to_owned(),
        }
    }

    /// A key shown without quotes (`#login`, a bundle ID) only when it cannot be mistaken for more
    /// of the line: anything with whitespace, a control character, a quote, a bracket or `#` goes
    /// quoted and escaped, so text an app controls can never forge another line or flag.
    pub fn bare(text: &str) -> String {
        let plain = !text.is_empty()
            && text
                .chars()
                .all(|c| !is_blank_scalar(c) && !is_control_scalar(c) && !"\"\\[]()#=".contains(c));
        if plain {
            text.to_owned()
        } else {
            Self::quoted(text)
        }
    }

    /// One line per element: quotes and line breaks are escaped, never cut here (the agent
    /// projection already cut long text with `…`).
    pub fn quoted(text: &str) -> String {
        let escaped = text
            .replace('\\', "\\\\")
            .replace('"', "\\\"")
            .replace("\r\n", "\\n")
            .replace(['\n', '\r'], "\\n");
        // Any other control character (a tab, U+2028…) is spelled out, never passed through.
        let mut quoted = String::with_capacity(escaped.len() + 2);
        quoted.push('"');
        for c in escaped.chars() {
            if is_control_scalar(c) || c == '\u{2028}' || c == '\u{2029}' {
                quoted.push_str(&format!("\\u{{{:x}}}", u32::from(c)));
            } else {
                quoted.push(c);
            }
        }
        quoted.push('"');
        quoted
    }
}

/// The text as the element has it (a query matches it whole), or `None` when it is blank.
fn non_blank(text: &Option<String>) -> Option<&str> {
    text.as_deref()
        .filter(|text| !text.chars().all(is_blank_scalar))
}
