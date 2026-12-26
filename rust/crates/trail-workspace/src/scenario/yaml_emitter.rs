//! Writes a node tree as YAML, choosing each scalar's quoting as libyaml does.

use std::fmt::Write as _;
use std::rc::Rc;

use super::yaml_node::{Node, NodeKind, Scalar, ScalarStyle};

pub(crate) fn emit(node: &Node) -> String {
    let mut output = String::new();
    if is_block(node) {
        block(&mut output, node, 0, true);
    } else {
        inline(&mut output, node, false, 0);
        output.push('\n');
    }
    output
}

/// A non-empty collection written in block style.
fn is_block(node: &Node) -> bool {
    match &node.kind {
        NodeKind::Mapping { pairs, flow } => !flow && !pairs.is_empty(),
        NodeKind::Sequence { items, flow } => !flow && !items.is_empty(),
        _ => false,
    }
}

fn indent(output: &mut String, width: usize) {
    output.extend(std::iter::repeat_n(' ', width));
}

/// A block collection at `width`; `started` says the cursor already sits there.
fn block(output: &mut String, node: &Node, width: usize, started: bool) {
    match &node.kind {
        NodeKind::Mapping { pairs, .. } => {
            for (position, (key, value)) in pairs.iter().enumerate() {
                if position > 0 || !started {
                    indent(output, width);
                }
                inline(output, key, false, width);
                output.push(':');
                entry(output, value, width);
            }
        }
        NodeKind::Sequence { items, .. } => {
            for (position, item) in items.iter().enumerate() {
                if position > 0 || !started {
                    indent(output, width);
                }
                output.push_str("- ");
                if is_block(item) {
                    block(output, item, width + 2, true);
                } else {
                    inline(output, item, false, width + 2);
                    output.push('\n');
                }
            }
        }
        NodeKind::Scalar(_) | NodeKind::Alias => {}
    }
}

/// The value after a block mapping's `key:`.
fn entry(output: &mut String, value: &Rc<Node>, width: usize) {
    if is_block(value) {
        output.push('\n');
        // A sequence inside a mapping is not indented.
        let inner = if value.sequence().is_some() { width } else { width + 2 };
        block(output, value, inner, false);
    } else {
        output.push(' ');
        inline(output, value, false, width + 2);
        output.push('\n');
    }
}

fn inline(output: &mut String, node: &Node, in_flow: bool, width: usize) {
    match &node.kind {
        NodeKind::Scalar(scalar) => write_scalar(output, scalar, in_flow, width),
        NodeKind::Mapping { pairs, .. } => {
            output.push('{');
            for (position, (key, value)) in pairs.iter().enumerate() {
                if position > 0 {
                    output.push_str(", ");
                }
                inline(output, key, true, width);
                output.push_str(": ");
                inline(output, value, true, width);
            }
            output.push('}');
        }
        NodeKind::Sequence { items, .. } => {
            output.push('[');
            for (position, item) in items.iter().enumerate() {
                if position > 0 {
                    output.push_str(", ");
                }
                inline(output, item, true, width);
            }
            output.push(']');
        }
        NodeKind::Alias => {}
    }
}

/// Which styles can write a text and read it back.
struct Allowed {
    flow_plain: bool,
    block_plain: bool,
    single_quoted: bool,
}

fn printable(character: char) -> bool {
    matches!(character, '\n' | ' '..='~' | '\u{85}' | '\u{a0}'..='\u{d7ff}' | '\u{e000}'..='\u{fffd}')
        && character != '\u{feff}'
}

fn line_break(character: char) -> bool {
    matches!(character, '\r' | '\n' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

fn analyze(value: &str) -> Allowed {
    if value.is_empty() {
        return Allowed { flow_plain: false, block_plain: true, single_quoted: true };
    }
    let characters: Vec<char> = value.chars().collect();
    let blank_at = |index: usize| characters.get(index).is_none_or(|&c| c == ' ' || c == '\t' || line_break(c));
    let marker = value.starts_with("---") || value.starts_with("...");
    let (mut flow_indicators, mut block_indicators) = (marker, marker);
    let mut special = false;
    let (mut leading, mut trailing, mut breaks) = (false, false, false);
    let (mut break_space, mut space_break) = (false, false);
    let (mut previous_space, mut previous_break) = (false, false);
    for (index, &character) in characters.iter().enumerate() {
        let preceded_by_blank = index == 0 || blank_at(index - 1);
        if index == 0 {
            match character {
                '#' | ',' | '[' | ']' | '{' | '}' | '&' | '*' | '!' | '|' | '>' | '\'' | '"' | '%' | '@' | '`' => {
                    (flow_indicators, block_indicators) = (true, true);
                }
                '?' | ':' => {
                    flow_indicators = true;
                    block_indicators |= blank_at(index + 1);
                }
                '-' if blank_at(index + 1) => (flow_indicators, block_indicators) = (true, true),
                _ => {}
            }
        } else {
            match character {
                ',' | '?' | '[' | ']' | '{' | '}' => flow_indicators = true,
                ':' => {
                    flow_indicators = true;
                    block_indicators |= blank_at(index + 1);
                }
                '#' if preceded_by_blank => (flow_indicators, block_indicators) = (true, true),
                _ => {}
            }
        }
        special |= !printable(character);
        let last = index + 1 == characters.len();
        if character == ' ' {
            leading |= index == 0;
            trailing |= last;
            break_space |= previous_break;
            (previous_space, previous_break) = (true, false);
        } else if line_break(character) {
            breaks = true;
            leading |= index == 0;
            trailing |= last;
            space_break |= previous_space;
            (previous_space, previous_break) = (false, true);
        } else {
            (previous_space, previous_break) = (false, false);
        }
    }
    let mut allowed = Allowed { flow_plain: true, block_plain: true, single_quoted: true };
    if leading || trailing || breaks {
        (allowed.flow_plain, allowed.block_plain) = (false, false);
    }
    if break_space || space_break || special {
        allowed = Allowed { flow_plain: false, block_plain: false, single_quoted: false };
    }
    allowed.flow_plain &= !flow_indicators;
    allowed.block_plain &= !block_indicators;
    allowed
}

fn write_scalar(output: &mut String, scalar: &Scalar, in_flow: bool, width: usize) {
    let allowed = analyze(&scalar.value);
    let mut style = match scalar.style {
        ScalarStyle::Any => ScalarStyle::Plain,
        ScalarStyle::Block => ScalarStyle::DoubleQuoted,
        style => style,
    };
    // An empty plain scalar read from the file is a null: it stays as written.
    let written_empty = scalar.style == ScalarStyle::Plain && scalar.value.is_empty() && !in_flow;
    if style == ScalarStyle::Plain && !written_empty {
        let plain = if in_flow { allowed.flow_plain } else { allowed.block_plain && !scalar.value.is_empty() };
        if !plain {
            style = ScalarStyle::SingleQuoted;
        }
    }
    if style == ScalarStyle::SingleQuoted && !allowed.single_quoted {
        style = ScalarStyle::DoubleQuoted;
    }
    match style {
        ScalarStyle::SingleQuoted => single_quoted(output, &scalar.value, width),
        ScalarStyle::DoubleQuoted => double_quoted(output, &scalar.value),
        _ => output.push_str(&scalar.value),
    }
}

/// A line break inside single quotes is written twice (a single one folds into a space).
fn single_quoted(output: &mut String, value: &str, width: usize) {
    output.push('\'');
    let mut breaks = false;
    for character in value.chars() {
        if line_break(character) {
            if !breaks && character == '\n' {
                output.push('\n');
            }
            output.push(character);
            breaks = true;
            continue;
        }
        if breaks {
            indent(output, width);
            breaks = false;
        }
        if character == '\'' {
            output.push('\'');
        }
        output.push(character);
    }
    if breaks {
        indent(output, width);
    }
    output.push('\'');
}

fn double_quoted(output: &mut String, value: &str) {
    output.push('"');
    for character in value.chars() {
        let escape = match character {
            '\0' => "0",
            '\u{7}' => "a",
            '\u{8}' => "b",
            '\t' => "t",
            '\n' => "n",
            '\u{b}' => "v",
            '\u{c}' => "f",
            '\r' => "r",
            '\u{1b}' => "e",
            '"' => "\"",
            '\\' => "\\",
            '\u{85}' => "N",
            '\u{a0}' => "_",
            '\u{2028}' => "L",
            '\u{2029}' => "P",
            character if printable(character) => {
                output.push(character);
                continue;
            }
            character => {
                let code = u32::from(character);
                // Writing to a `String` cannot fail.
                let _ = match code {
                    0..=0xff => write!(output, "\\x{code:02X}"),
                    0x100..=0xffff => write!(output, "\\u{code:04X}"),
                    _ => write!(output, "\\U{code:08X}"),
                };
                continue;
            }
        };
        output.push('\\');
        output.push_str(escape);
    }
    output.push('"');
}
