//! Limits and the checks that run on the text before it is composed.
//!
//! An alias replaced with its whole anchored node, or a node walked recursively, lets a few lines
//! of nested aliases or brackets cost exponential time or a stack overflow inside a parser, before
//! any node exists. These checks read the text once, in linear time, and stop such a file with a
//! diagnostic at the line and column that crosses the limit.

use super::{
    ScenarioDiagnostic, ScenarioDiagnosticCode, ScenarioDiagnosticLimit, ScenarioDiagnosticLimitKind as Kind,
    ScenarioSourcePosition,
};

pub struct ScenarioLimits;

impl ScenarioLimits {
    /// The text of one file, in UTF-8 bytes.
    pub const SOURCE_BYTES: usize = 1_048_576;
    /// Nested collections (block and flow) in one file.
    pub const DEPTH: usize = 64;
    /// One scalar, in UTF-8 bytes.
    pub const SCALAR_BYTES: usize = 65_536;
    /// `*` characters that could start an alias (after a blank, a line start or one of `[{,:`),
    /// anywhere in one file, quoted or not. Every alias needs one, and `n` aliases can multiply a
    /// node at most about 3^(n/3) times, so this bounds the work a parser does on an alias even if
    /// the text scan misses it. A `*` inside a word (`*bold*`, `a*b`) never starts one and is not
    /// counted.
    pub const ASTERISKS: usize = 40;
    /// Nodes the reader visits across all its walks of one file: a file of the size limit holds
    /// about half a million nodes at most, and each of the four walks visits each once.
    pub const NODE_VISITS: usize = 4_000_000;
    pub const STEPS: usize = 1_000;
    pub const VARIABLES: usize = 200;
}

/// The first problem that makes the text unsafe to compose.
pub(super) fn first_problem(source: &str) -> Option<ScenarioDiagnostic> {
    let size = source.len();
    if size > ScenarioLimits::SOURCE_BYTES {
        return Some(too_large(
            ScenarioSourcePosition::new(1, 1),
            Kind::FileSize,
            ScenarioLimits::SOURCE_BYTES,
            format!("The file is {size} bytes; a Scenario file has at most {} bytes.", ScenarioLimits::SOURCE_BYTES),
        ));
    }
    let bytes = source.as_bytes();
    unsupported_text(bytes).or_else(|| Scanner::new(bytes).run()).or_else(|| too_many_asterisks(bytes))
}

fn problem(position: ScenarioSourcePosition, message: impl Into<String>) -> ScenarioDiagnostic {
    ScenarioDiagnostic::new(position, "", ScenarioDiagnosticCode::Syntax, message)
}

fn too_large(position: ScenarioSourcePosition, kind: Kind, maximum: usize, message: String) -> ScenarioDiagnostic {
    ScenarioDiagnostic::too_large(position, "", ScenarioDiagnosticLimit::new(kind, maximum), message)
}

fn is_character_start(byte: u8) -> bool {
    byte & 0xC0 != 0x80
}

/// A line feed, or a carriage return without one.
fn ends_line(bytes: &[u8], index: usize) -> bool {
    bytes[index] == b'\n' || (bytes[index] == b'\r' && bytes.get(index + 1) != Some(&b'\n'))
}

/// A backstop that holds whatever the scan misses: an alias needs a `*` that follows a blank, a
/// line start or a flow indicator, so the count bounds what aliases can do. Read after the scan,
/// so a real alias is reported at itself.
fn too_many_asterisks(bytes: &[u8]) -> Option<ScenarioDiagnostic> {
    let (mut line, mut line_start, mut asterisks) = (1, 0, 0);
    for (index, &byte) in bytes.iter().enumerate() {
        let starts_alias = index.checked_sub(1).is_none_or(|previous| b" \t\n\r[{,:".contains(&bytes[previous]));
        if byte == b'*' && starts_alias {
            asterisks += 1;
            if asterisks > ScenarioLimits::ASTERISKS {
                let column = 1 + bytes[line_start..index].iter().filter(|&&byte| is_character_start(byte)).count();
                return Some(too_large(
                    ScenarioSourcePosition::new(line, column),
                    Kind::Aliases,
                    ScenarioLimits::ASTERISKS,
                    format!(
                        "The file has more than {} `*` characters that start a word; a Scenario has no aliases, \
                         so this many is refused.",
                        ScenarioLimits::ASTERISKS
                    ),
                ));
            }
        } else if ends_line(bytes, index) {
            line += 1;
            line_start = index + 1;
        }
    }
    None
}

/// Text the scan cannot read the way a YAML parser does, or that would let it be fooled, refused at
/// its position:
/// - a parser may also end a line at U+0085, U+2028 and U+2029; the scan ends it only at `\n` and
///   `\r`.
/// - a parser may skip a U+FEFF at the start of a line and the scan would read it as text, so what
///   follows could pass unseen. A leading one is removed by the caller before the guard runs.
fn unsupported_text(bytes: &[u8]) -> Option<ScenarioDiagnostic> {
    let (mut line, mut column) = (1, 1);
    for index in 0..bytes.len() {
        let rest = &bytes[index..];
        if rest.starts_with("\u{85}".as_bytes())
            || rest.starts_with("\u{2028}".as_bytes())
            || rest.starts_with("\u{2029}".as_bytes())
        {
            return Some(problem(
                ScenarioSourcePosition::new(line, column),
                "The Unicode line separators U+0085, U+2028 and U+2029 are not supported; end a line with a line feed.",
            ));
        }
        if rest.starts_with("\u{FEFF}".as_bytes()) {
            return Some(problem(
                ScenarioSourcePosition::new(line, column),
                "The byte order mark U+FEFF is only allowed once, at the start of the file.",
            ));
        }
        if ends_line(bytes, index) {
            line += 1;
            column = 1;
        } else if is_character_start(bytes[index]) {
            column += 1;
        }
    }
    None
}

fn is_break(byte: Option<u8>) -> bool {
    matches!(byte, None | Some(b'\n' | b'\r'))
}

fn is_blank(byte: Option<u8>) -> bool {
    matches!(byte, None | Some(b' ' | b'\t' | b'\n' | b'\r'))
}

/// A lexical pass that only knows where a YAML token can start: in quoted text, block scalars,
/// comments and inside a plain scalar, `&` and `*` are text. Doubt resolves toward reading more,
/// never less: an unusual layout may be refused, an alias is never missed.
struct Scanner<'a> {
    bytes: &'a [u8],
    index: usize,
    line: usize,
    line_start: usize,
    flow_depth: usize,
    indents: Vec<usize>,
    quote: Option<u8>,
    block_parent: Option<isize>,
    /// Set when the last line ended inside a plain scalar: lines indented deeper than this (any
    /// line, inside brackets) continue the scalar and are text, not tokens.
    plain_parent: Option<isize>,
}

/// Where the reading of one line stands.
struct LineState {
    entry: isize,
    dash_column: isize,
    dashes: usize,
    expect_token: bool,
    first_token_column: Option<isize>,
    after_quote: bool,
    continuation_parent: Option<isize>,
}

impl LineState {
    fn new(entry: isize, expect_token: bool) -> Self {
        Self {
            entry,
            dash_column: -1,
            dashes: 0,
            expect_token,
            first_token_column: None,
            after_quote: false,
            continuation_parent: None,
        }
    }
}

fn signed(value: usize) -> isize {
    isize::try_from(value).unwrap_or(isize::MAX)
}

impl<'a> Scanner<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self {
            bytes,
            index: 0,
            line: 1,
            line_start: 0,
            flow_depth: 0,
            indents: Vec::new(),
            quote: None,
            block_parent: None,
            plain_parent: None,
        }
    }

    fn at(&self, index: usize) -> Option<u8> {
        self.bytes.get(index).copied()
    }

    /// Columns count characters: UTF-8 continuation bytes are skipped.
    fn position(&self, offset: usize) -> ScenarioSourcePosition {
        let before = &self.bytes[self.line_start..offset];
        let column = 1 + before.iter().filter(|&&byte| is_character_start(byte)).count();
        ScenarioSourcePosition::new(self.line, column)
    }

    fn run(mut self) -> Option<ScenarioDiagnostic> {
        while self.index < self.bytes.len() {
            if let Some(found) = self.scan_line() {
                return Some(found);
            }
            // `index` is at the line break (or the end).
            if self.index < self.bytes.len() {
                if self.at(self.index) == Some(b'\r') && self.at(self.index + 1) == Some(b'\n') {
                    self.index += 1;
                }
                self.index += 1;
                self.line += 1;
                self.line_start = self.index;
            }
        }
        None
    }

    /// Reads to the end of the current line. Leaves `index` on its break.
    fn scan_line(&mut self) -> Option<ScenarioDiagnostic> {
        let mut cursor = self.index;
        if let Some(open) = self.quote {
            let Some(end) = self.close_quote(open, &mut cursor) else {
                self.index = cursor;
                return None;
            };
            self.quote = None;
            let mut state = LineState::new(0, false);
            state.after_quote = true;
            return self.scan_tokens(end, state);
        }
        let mut indent = 0;
        while self.at(cursor) == Some(b' ') {
            cursor += 1;
            indent += 1;
        }
        if let Some(parent) = self.plain_parent {
            if is_break(self.at(cursor)) {
                self.index = cursor;
                return None;
            }
            if self.at(cursor) != Some(b'#') && (self.flow_depth > 0 || signed(indent) > parent) {
                let mut state = LineState::new(signed(indent), false);
                state.continuation_parent = Some(parent);
                return self.scan_tokens(cursor, state);
            }
            self.plain_parent = None;
        }
        if let Some(parent) = self.block_parent {
            if is_break(self.at(cursor)) || signed(indent) > parent {
                self.index = self.skip_to_break(cursor);
                return None;
            }
            self.block_parent = None;
        }
        if self.at(cursor) == Some(b'%') && indent == 0 {
            self.index = self.skip_to_break(cursor);
            return None;
        }
        if self.flow_depth == 0 && !is_break(self.at(cursor)) && self.at(cursor) != Some(b'#') {
            if indent == 0 && self.is_document_marker(cursor) {
                self.indents.clear();
                cursor += 3;
            } else {
                while self.indents.last().is_some_and(|&last| last >= indent) {
                    self.indents.pop();
                }
                self.indents.push(indent);
            }
            if self.indents.len() > ScenarioLimits::DEPTH {
                return Some(self.depth_problem(cursor));
            }
        }
        self.scan_tokens(cursor, LineState::new(signed(indent), true))
    }

    fn is_document_marker(&self, cursor: usize) -> bool {
        let marker = self.at(cursor);
        matches!(marker, Some(b'-' | b'.'))
            && self.at(cursor + 1) == marker
            && self.at(cursor + 2) == marker
            && is_blank(self.at(cursor + 3))
    }

    fn depth_problem(&self, cursor: usize) -> ScenarioDiagnostic {
        too_large(
            self.position(cursor),
            Kind::Nesting,
            ScenarioLimits::DEPTH,
            format!("The file nests collections deeper than {} levels.", ScenarioLimits::DEPTH),
        )
    }

    fn skip_to_break(&self, start: usize) -> usize {
        let mut cursor = start;
        while !is_break(self.at(cursor)) {
            cursor += 1;
        }
        cursor
    }

    /// From `cursor` (just after the opening quote, or at the start of a continuation line) to just
    /// past the closing quote on this line; `None` when the line ends first.
    fn close_quote(&self, open: u8, cursor: &mut usize) -> Option<usize> {
        while let Some(byte) = self.at(*cursor).filter(|&byte| !is_break(Some(byte))) {
            if open == b'"' && byte == b'\\' {
                // An escaped line break stays for `run`, which counts the line.
                *cursor += if is_break(self.at(*cursor + 1)) { 1 } else { 2 };
                continue;
            }
            if byte == open {
                if open == b'\'' && self.at(*cursor + 1) == Some(open) {
                    *cursor += 2;
                    continue;
                }
                return Some(*cursor + 1);
            }
            *cursor += 1;
        }
        *cursor = (*cursor).min(self.bytes.len());
        None
    }

    fn scan_tokens(&mut self, start: usize, mut state: LineState) -> Option<ScenarioDiagnostic> {
        let mut cursor = start;
        let mut saw_colon = false;
        let mut in_plain = false;
        self.plain_parent = None;
        let mut previous = if state.after_quote { b'"' } else { b' ' };

        while let Some(byte) = self.at(cursor).filter(|&byte| !is_break(Some(byte))) {
            let column = signed(cursor - self.line_start);
            let next = self.at(cursor + 1);
            match byte {
                b' ' | b'\t' => {
                    cursor += 1;
                    previous = b' ';
                    continue;
                }
                b'#' if is_blank(Some(previous)) || cursor == self.line_start => {
                    self.index = self.skip_to_break(cursor);
                    return None;
                }
                b'&' | b'*' if state.expect_token => {
                    let name = if byte == b'&' { "anchors (&name)" } else { "aliases (*name)" };
                    return Some(problem(
                        self.position(cursor),
                        format!("YAML {name} are not supported in a Scenario; write the value out."),
                    ));
                }
                b'"' | b'\'' if state.expect_token => {
                    let mut inner = cursor + 1;
                    let Some(end) = self.close_quote(byte, &mut inner) else {
                        self.quote = Some(byte);
                        self.index = inner;
                        return None;
                    };
                    cursor = end;
                    previous = byte;
                    in_plain = false;
                    state.expect_token = false;
                    state.first_token_column.get_or_insert(column);
                    // A quoted key: `"a": b` and `"a":b` (flow) both end the key here.
                    if self.at(cursor) == Some(b':') && (is_blank(self.at(cursor + 1)) || self.flow_depth > 0) {
                        cursor += 1;
                        state.expect_token = true;
                        previous = b' ';
                        saw_colon = true;
                    }
                    continue;
                }
                b'|' | b'>' if state.expect_token && self.flow_depth == 0 => {
                    // A plain scalar never starts with `|` or `>`: this is a block scalar header,
                    // and its indented lines are text.
                    let owner = match state.first_token_column {
                        Some(first) if first != column => first,
                        _ => state.dash_column,
                    };
                    // A header alone on its line (`key:` then `|`) has no dash or key before it on
                    // this line: its owner is the enclosing collection, one level up.
                    let enclosing = self.indents.len().checked_sub(2).map_or(-1, |index| signed(self.indents[index]));
                    self.block_parent = Some(if owner >= 0 { owner } else { enclosing });
                    self.index = self.skip_to_break(cursor + 1);
                    return None;
                }
                b'[' | b'{' if state.expect_token => {
                    self.flow_depth += 1;
                    if self.indents.len() + state.dashes + self.flow_depth > ScenarioLimits::DEPTH {
                        return Some(self.depth_problem(cursor));
                    }
                    state.first_token_column.get_or_insert(column);
                    cursor += 1;
                    previous = byte;
                    in_plain = false;
                    continue;
                }
                b']' | b'}' if self.flow_depth > 0 => {
                    self.flow_depth -= 1;
                    cursor += 1;
                    previous = byte;
                    in_plain = false;
                    state.expect_token = false;
                    continue;
                }
                b',' if self.flow_depth > 0 => {
                    cursor += 1;
                    in_plain = false;
                    previous = byte;
                    state.expect_token = true;
                    continue;
                }
                // `? ` is an explicit key in a flow collection too; `- ` only starts a block entry.
                b'-' | b'?' if state.expect_token && is_blank(next) && (self.flow_depth == 0 || byte == b'?') => {
                    state.dash_column = column;
                    state.dashes += 1;
                    if self.indents.len() + state.dashes + self.flow_depth > ScenarioLimits::DEPTH + 1 {
                        return Some(self.depth_problem(cursor));
                    }
                    cursor += 1;
                    previous = b' ';
                    state.first_token_column = None;
                    in_plain = false;
                    continue;
                }
                // In a flow collection every `:` may end a key (`{"a":*x}`, `{[a]:*x}`): reading
                // the next token as a node only ever reads more.
                b':' if is_blank(next) || self.flow_depth > 0 => {
                    cursor += 1;
                    previous = b' ';
                    in_plain = false;
                    saw_colon = true;
                    state.expect_token = true;
                    state.first_token_column.get_or_insert(column);
                    continue;
                }
                b'!' if state.expect_token => {
                    // A tag precedes its node: skip it and keep expecting one.
                    if next == Some(b'<') {
                        // A verbatim tag `!<...>` runs to its `>`.
                        while self.at(cursor).is_some_and(|byte| !is_break(Some(byte)) && byte != b'>') {
                            cursor += 1;
                        }
                        if self.at(cursor) == Some(b'>') {
                            cursor += 1;
                        }
                    } else {
                        // In a flow collection a tag also ends at its indicators.
                        while let Some(byte) = self.at(cursor).filter(|&byte| !is_blank(Some(byte))) {
                            if self.flow_depth > 0 && b",[]{}".contains(&byte) {
                                break;
                            }
                            cursor += 1;
                        }
                    }
                    previous = b' ';
                    continue;
                }
                _ => {}
            }
            state.first_token_column.get_or_insert(column);
            state.expect_token = false;
            in_plain = true;
            previous = byte;
            cursor += 1;
        }
        self.index = cursor.min(self.bytes.len());
        if in_plain {
            let own = if state.dash_column >= 0 && !saw_colon {
                state.dash_column
            } else {
                state.first_token_column.unwrap_or(state.entry)
            };
            self.plain_parent = Some(if self.flow_depth > 0 { -1 } else { state.continuation_parent.unwrap_or(own) });
        }
        None
    }
}
