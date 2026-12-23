//! Server-wide guidance every client loads at connection, before any tool. With tool search (Claude
//! Code, Codex) it is the only Trail text the model reads before searching for a tool, so it says
//! what Trail is for, the loop, and where the rest lives (the skill resources).

use crate::toolsets::{self, TrailMcpSessionToolsets};

pub const INSTRUCTIONS: &str = include_str!("instructions.md");

/// The static instructions plus one line for the toolsets that are off in this session; when the
/// daemon did not answer at start (`known` false), a line that says so instead of claiming them off.
pub fn instructions(session: &TrailMcpSessionToolsets, known: bool) -> String {
    let extra = if known {
        toolsets::off_line(&session.enabled, session.pinned)
    } else {
        Some(toolsets::UNKNOWN_LINE.to_owned())
    };
    match extra {
        Some(line) => format!("{INSTRUCTIONS}\n\n{line}"),
        None => INSTRUCTIONS.to_owned(),
    }
}
