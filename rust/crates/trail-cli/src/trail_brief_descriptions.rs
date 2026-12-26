//! The text of the brief results: one verdict line, then, when the call waited, the screen after it
//! rendered exactly as `trail snapshot` prints it. The facts come from the `*Brief` types, the same
//! ones MCP serializes, so both surfaces say the same thing.

use serde::Serialize;
use serde_json::Value;
use trail_client_models::{
    ActionBrief, ActionReceipt, FieldBrief, PerceptionCompactRenderer, PerceptionFormat, PerceptionSnapshot,
    ScrollBrief, ScrollMovement, ScrollResult, SynchronizationBrief, SynchronizationMode, SynchronizationResult,
    SynchronizationTerminal,
};

/// `tap performed · changed`, then the screen. With no wait (`completion: dispatch`) only the line.
pub fn input_brief_description(receipt: &ActionReceipt) -> String {
    let brief = ActionBrief::new(receipt, PerceptionFormat::Compact);
    let mut parts = vec![format!("{} {}", raw(&receipt.kind), raw(&brief.outcome))];
    if let Some(terminal) = brief.terminal {
        parts.push(raw(&terminal));
        if terminal != SynchronizationTerminal::Changed
            && let Some(changed) = brief.changed
        {
            parts.push(changed_word(changed));
        }
    }
    if let Some(failure) = brief.failure_code {
        parts.push(format!("failure {}", failure.as_str()));
    }
    if let Some(matched_by) = &brief.matched_by {
        parts.push(format!("matched by {}", raw(matched_by)));
    }
    if let Some(field) = &brief.field {
        parts.push(field_brief_description(field));
    }
    if let Some(scrolled) = &brief.scrolled {
        parts.push(format!("scrolled {}", scroll_movement_description(scrolled)));
    }
    if let Some(element) = &brief.element {
        parts.push(format!("element {}", raw(&element.state)));
    }
    let wait = receipt.synchronization.as_ref().filter(|wait| wait.mode != SynchronizationMode::Dispatch);
    let mut line = parts.join(" · ");
    if let Some(notice) =
        receipt.screen_reader.as_ref().and_then(|reader| reader.touch_bypass_notice("`trail screen-reader do`"))
    {
        line.push('\n');
        line.push_str(&notice);
    }
    brief_text(line, wait.and_then(|wait| wait.terminal_snapshot.as_deref()))
}

/// `wait changed`, `wait settled · unchanged`, `element wait satisfied · actionable`, then the screen.
pub fn synchronization_brief_description(result: &SynchronizationResult, label: &str) -> String {
    let brief = SynchronizationBrief::new(result, PerceptionFormat::Compact);
    let mut parts = vec![format!("{label} {}", raw(&brief.terminal))];
    if brief.element.is_none() && brief.terminal != SynchronizationTerminal::Changed {
        parts.push(changed_word(brief.changed));
    }
    if let Some(element) = &brief.element {
        parts.push(raw(&element.state));
    }
    if let Some(failure) = brief.failure_code {
        parts.push(format!("failure {}", failure.as_str()));
    }
    brief_text(parts.join(" · "), result.terminal_snapshot.as_deref())
}

/// `scrolled 3 swipes down, reached the end · element actionable`, then the screen.
pub fn scroll_brief_description(result: &ScrollResult) -> String {
    let brief = ScrollBrief::new(result, PerceptionFormat::Compact);
    let mut parts = vec![format!("scrolled {}", scroll_movement_description(&brief.movement()))];
    if let Some(element) = &brief.element {
        parts.push(format!("element {}", raw(&element.state)));
    }
    brief_text(parts.join(" · "), result.terminal_snapshot.as_ref())
}

pub fn scroll_movement_description(movement: &ScrollMovement) -> String {
    let plural = if movement.swipes == 1 { "swipe" } else { "swipes" };
    let end = if movement.reached_end { ", reached the end" } else { "" };
    format!("{} {plural} {}{end}", movement.swipes, raw(&movement.direction))
}

/// `field "123.456.789-09"`, `field secure, text not checked`, `field "…" (clipped)`: what the field holds, as read.
pub fn field_brief_description(field: &FieldBrief) -> String {
    let Some(value) = &field.value else { return "field secure, text not checked".to_owned() };
    let clipped = if field.clipped == Some(true) { " (clipped)" } else { "" };
    format!("field {value:?}{clipped}")
}

fn changed_word(changed: bool) -> String {
    if changed { "changed" } else { "unchanged" }.to_owned()
}

fn brief_text(line: String, snapshot: Option<&PerceptionSnapshot>) -> String {
    match snapshot {
        Some(snapshot) => format!("{line}\n{}", PerceptionCompactRenderer::text(snapshot)),
        None => line,
    }
}

/// The name a value has on the wire.
pub(crate) fn raw<T: Serialize>(value: &T) -> String {
    match serde_json::to_value(value) {
        Ok(Value::String(name)) => name,
        Ok(other) => other.to_string(),
        Err(_) => String::from("unknown"),
    }
}
