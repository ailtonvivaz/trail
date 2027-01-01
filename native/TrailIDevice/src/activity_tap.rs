//! Reads the blocks the instruments activity trace tap pushes, and takes from them the HTTP archive entries of one
//! process.
//!
//! A block is a run of 16-bit little-endian words that drive a stack. The state carries over from one block to the
//! next, until the device resets it:
//! - top bits `10`: 14 bits of a value, and more follow; `11`: its last 14 bits, and the value is pushed. The bits
//!   fill the value's bytes in order, and the groups at the end that only repeat the pad byte are not sent, which can
//!   cut the value inside a byte. Numbers are little endian.
//! - anything else is an operation in the high byte with its operand in the low one (see `TapDecoder::operation`).
//!
//! A log line is a row of the table `os-log`. Its `process` column is a tuple that starts with the process id, and
//! its `message` column holds the archive as a length followed by 8-byte pieces. CFNetwork writes a large entry as
//! several lines of the same thread, each one `PART_BYTES` long but the last.
//!
//! A line of another process, or one whose process cannot be read, is dropped before its message is looked at: only
//! how many there were goes on. Nothing here keeps, prints or reports their content.

use std::collections::HashMap;
use std::sync::Arc;

use serde_json::Value as Json;

/// Bytes of every part of an entry but the last one.
const PART_BYTES: usize = 30_720;
/// Largest entry kept: two bodies of 1 MiB (the device's own limit) in base64, with their headers.
const MAX_ENTRY_BYTES: usize = 4 * 1024 * 1024;
/// Threads with an entry half read. One thread writes an entry without pause, so more than this is a stream that
/// lost its ends.
const MAX_OPEN_ENTRIES: usize = 64;
/// 14-bit groups of the longest value a block may hold.
const MAX_VALUE_GROUPS: usize = 64 * 1024;
/// 14-bit groups that hold a value of up to 8 bytes.
const NUMBER_GROUPS: usize = 5;
/// The stack is addressed with 16 bits.
const MAX_DEPTH: usize = u16::MAX as usize;
/// Tuples inside tuples. A row nests a handful.
const MAX_NESTING: usize = 16;
/// Largest cost of the whole stack (see `Value::cost`), under a hundred megabytes. It also bounds a walk of any value.
const MAX_COST: usize = 4 * 1024 * 1024;

const LOG_TABLE: &str = "os-log";
pub(crate) const SUBSYSTEM: &str = "com.apple.CFNetwork";
pub(crate) const CATEGORY: &str = "HAR";

/// The stream is not what this reader knows: nothing after it can be attributed to a process.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Unreadable(pub(crate) &'static str);

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Counts {
    /// Complete entries of the process.
    pub(crate) entries: u64,
    /// Archive lines of other processes, dropped.
    pub(crate) other_processes: u64,
    /// Entries of the process that came incomplete or too large, dropped.
    pub(crate) broken: u64,
}

#[derive(Debug, Clone)]
enum Value {
    Null,
    /// A value of up to 8 bytes.
    Word(u64),
    Bytes(Arc<[u8]>),
    Tuple(Tuple),
}

#[derive(Debug, Clone)]
struct Tuple {
    items: Arc<[Value]>,
    nesting: usize,
    cost: usize,
}

impl Tuple {
    fn new(items: Vec<Value>) -> Result<Self, Unreadable> {
        let nesting = 1 + items.iter().map(Value::nesting).max().unwrap_or(0);
        if nesting > MAX_NESTING {
            return Err(Unreadable("the tuples nest too deep"));
        }
        // The items come off the stack, whose cost is bounded, so the sum is too.
        let cost = 1 + items.iter().map(Value::cost).sum::<usize>();
        Ok(Self { items: items.into(), nesting, cost })
    }
}

impl Value {
    fn nesting(&self) -> usize {
        match self {
            Self::Tuple(tuple) => tuple.nesting,
            _ => 0,
        }
    }

    /// What the value takes, in units of one value or 8 bytes. What a tuple repeats counts each time.
    fn cost(&self) -> usize {
        match self {
            Self::Null | Self::Word(_) => 1,
            Self::Bytes(bytes) => 1 + bytes.len() / 8,
            Self::Tuple(tuple) => tuple.cost,
        }
    }

    fn word(&self) -> Option<u64> {
        match self {
            Self::Word(word) => Some(*word),
            _ => None,
        }
    }

    fn items(&self) -> Option<&[Value]> {
        match self {
            Self::Tuple(tuple) => Some(&tuple.items),
            _ => None,
        }
    }

    /// A short string: the bytes before its NUL.
    fn is_text(&self, text: &str) -> bool {
        let word;
        let bytes: &[u8] = match self {
            Self::Word(value) => {
                word = value.to_le_bytes();
                &word
            }
            Self::Bytes(bytes) => bytes,
            _ => return false,
        };
        bytes.split(|byte| *byte == 0).next() == Some(text.as_bytes())
    }

    /// The bytes of a length followed by 8-byte pieces.
    fn data(&self) -> Option<Vec<u8>> {
        let (length, pieces) = self.items()?.split_first()?;
        let length = usize::try_from(length.word()?).ok()?;
        if length == 0 || length.div_ceil(8) != pieces.len() {
            return None;
        }
        let mut bytes = Vec::with_capacity(pieces.len() * 8);
        for piece in pieces {
            bytes.extend_from_slice(&piece.word()?.to_le_bytes());
        }
        bytes.truncate(length);
        Some(bytes)
    }

    /// The longest data anywhere in a message: the archive, next to the tags of its other pieces.
    fn longest_data(&self) -> Option<Vec<u8>> {
        self.data().or_else(|| self.items()?.iter().filter_map(Self::longest_data).max_by_key(Vec::len))
    }
}

/// Where the columns of `os-log` are; the device names them when it defines the table.
#[derive(Debug, Clone, Copy)]
struct LogColumns {
    process: usize,
    thread: usize,
    subsystem: usize,
    category: usize,
    message: usize,
}

#[derive(Debug, Clone, Copy)]
struct Table {
    width: usize,
    log: Option<LogColumns>,
}

pub(crate) struct TapDecoder {
    pid: u32,
    stack: Vec<Value>,
    /// The cost of every value on the stack.
    cost: usize,
    tables: HashMap<u8, Table>,
    /// The 14-bit groups of the value being read.
    groups: Vec<u16>,
    pad: u8,
    /// The parts of an entry so far, by the thread that writes it.
    open: HashMap<u64, Vec<u8>>,
    counts: Counts,
}

impl TapDecoder {
    pub(crate) fn new(pid: u32) -> Self {
        Self {
            pid,
            stack: Vec::new(),
            cost: 0,
            tables: HashMap::new(),
            groups: Vec::new(),
            pad: 0,
            open: HashMap::new(),
            counts: Counts::default(),
        }
    }

    pub(crate) fn counts(&self) -> Counts {
        self.counts
    }

    /// Reads one block and answers the entries of the process that it completed.
    pub(crate) fn read(&mut self, block: &[u8]) -> Result<Vec<Json>, Unreadable> {
        if !block.len().is_multiple_of(2) {
            return Err(Unreadable("a block ends in the middle of a word"));
        }
        let mut entries = Vec::new();
        for word in block.chunks_exact(2) {
            let word = u16::from_le_bytes([word[0], word[1]]);
            if word >> 15 == 1 {
                if self.groups.len() >= MAX_VALUE_GROUPS {
                    return Err(Unreadable("a value is too long"));
                }
                self.groups.push(word & 0x3FFF);
                if word >> 14 == 0b11 {
                    let value = self.value();
                    self.push(value)?;
                }
                continue;
            }
            if !self.groups.is_empty() {
                return Err(Unreadable("a value has no end"));
            }
            let [operand, operation] = word.to_le_bytes();
            if let Some(entry) = self.operation(operation, operand)? {
                entries.push(entry);
            }
        }
        Ok(entries)
    }

    fn value(&mut self) -> Value {
        let number = self.groups.len() <= NUMBER_GROUPS;
        let mut bytes = Vec::with_capacity((self.groups.len() * 14).div_ceil(8).max(8));
        let (mut bits, mut count) = (0u32, 0u32);
        for group in self.groups.drain(..) {
            bits = (bits << 14) | u32::from(group);
            count += 14;
            while count >= 8 {
                count -= 8;
                bytes.push((bits >> count) as u8);
            }
            bits &= (1 << count) - 1;
        }
        if count > 0 {
            // The rest of a byte cut in the middle is the pad's.
            bytes.push((bits << (8 - count)) as u8 | (self.pad & (0xFF >> count)));
        }
        if number {
            bytes.resize(8, self.pad);
            return Value::Word(bytes.iter().rev().fold(0, |word, byte| (word << 8) | u64::from(*byte)));
        }
        Value::Bytes(bytes.into())
    }

    fn push(&mut self, value: Value) -> Result<(), Unreadable> {
        if self.stack.len() >= MAX_DEPTH {
            return Err(Unreadable("the stack is too deep"));
        }
        self.cost += value.cost();
        if self.cost > MAX_COST {
            return Err(Unreadable("the stack holds too much"));
        }
        self.stack.push(value);
        Ok(())
    }

    fn pop(&mut self, count: usize) -> Result<Vec<Value>, Unreadable> {
        let start = self.stack.len().checked_sub(count).ok_or(Unreadable("the stack is empty"))?;
        let values = self.stack.split_off(start);
        self.cost -= values.iter().map(Value::cost).sum::<usize>();
        Ok(values)
    }

    /// An index too large for the operand comes on the stack.
    fn pop_index(&mut self) -> Result<usize, Unreadable> {
        let value = self.pop(1)?;
        value[0].word().map(|word| usize::from(word as u16)).ok_or(Unreadable("an index is not a number"))
    }

    fn operation(&mut self, operation: u8, operand: u8) -> Result<Option<Json>, Unreadable> {
        match operation {
            // Defines table `operand`: two unused values, its name and the names of its columns.
            0x01 => {
                let definition = self.pop(4)?;
                let names = definition[3].items().ok_or(Unreadable("a table has no columns"))?;
                let log = if definition[2].is_text(LOG_TABLE) {
                    let column = |name| {
                        names
                            .iter()
                            .position(|value| value.is_text(name))
                            .ok_or(Unreadable("the log table lacks a column"))
                    };
                    Some(LogColumns {
                        process: column("process")?,
                        thread: column("thread")?,
                        subsystem: column("subsystem")?,
                        category: column("category")?,
                        message: column("message")?,
                    })
                } else {
                    None
                };
                self.tables.insert(operand, Table { width: names.len(), log });
            }
            // A row of table `operand`.
            0x02 => {
                let table = *self.tables.get(&operand).ok_or(Unreadable("a row is of an unknown table"))?;
                let row = self.pop(table.width)?;
                if let Some(columns) = table.log {
                    return Ok(self.log_row(&columns, &row));
                }
            }
            // Turns the time on top into the device's own time type: one value for another.
            0x05 => {
                if self.stack.is_empty() {
                    return Err(Unreadable("the stack is empty"));
                }
            }
            // Starts over.
            0x64 => {
                self.stack.clear();
                self.cost = 0;
                self.tables.clear();
                self.pad = 0;
            }
            // Pushes a copy of a value: `operand` places below the top, or at an index that starts at 1.
            0x65 => {
                let index = if operand == 0xFF {
                    self.pop_index()?.checked_sub(1)
                } else {
                    self.stack.len().checked_sub(1 + usize::from(operand))
                };
                let value = index.and_then(|index| self.stack.get(index)).cloned();
                self.push(value.ok_or(Unreadable("a reference leads nowhere"))?)?;
            }
            0x66 => self.pad = operand,
            0x68 => self.push(Value::Null)?,
            // Joins the last `operand` values, or every value from an index on, into one tuple.
            0x69 => {
                let count = if operand == 0xFF {
                    let start = self.pop_index()?;
                    self.stack.len().checked_sub(start).ok_or(Unreadable("a tuple starts above the stack"))?
                } else {
                    usize::from(operand)
                };
                let items = self.pop(count)?;
                self.push(Value::Tuple(Tuple::new(items)?))?;
            }
            0x6A => {
                self.pop(usize::from(operand))?;
            }
            // A checkpoint: the value on top says how deep the stack was before it.
            0x6B => {
                if self.pop_index()? != self.stack.len() {
                    return Err(Unreadable("the stack is out of step"));
                }
            }
            _ => return Err(Unreadable("an operation is unknown")),
        }
        Ok(None)
    }

    fn log_row(&mut self, columns: &LogColumns, row: &[Value]) -> Option<Json> {
        if !row[columns.category].is_text(CATEGORY) || !row[columns.subsystem].is_text(SUBSYSTEM) {
            return None;
        }
        let first = |column: usize| row[column].items()?.first()?.word();
        // A process id has 32 bits; anything else is not one.
        if first(columns.process).and_then(|pid| u32::try_from(pid).ok()) != Some(self.pid) {
            self.counts.other_processes += 1;
            return None;
        }
        let (Some(thread), Some(part)) = (first(columns.thread), row[columns.message].longest_data()) else {
            self.counts.broken += 1;
            return None;
        };
        self.part(thread, part)
    }

    /// Adds one part to the entry its thread is writing; the whole entry when this was the last one.
    fn part(&mut self, thread: u64, mut part: Vec<u8>) -> Option<Json> {
        let last = part.len() < PART_BYTES;
        while part.last() == Some(&0) {
            part.pop();
        }
        let mut entry = self.open.remove(&thread).unwrap_or_default();
        let fresh = entry.is_empty();
        if entry.len() + part.len() > MAX_ENTRY_BYTES {
            self.counts.broken += 1;
            return None;
        }
        entry.extend_from_slice(&part);
        if let Some(entry) = complete(&entry) {
            self.counts.entries += 1;
            return Some(entry);
        }
        if !last {
            if fresh && self.open.len() >= MAX_OPEN_ENTRIES {
                self.counts.broken += self.open.len() as u64;
                self.open.clear();
            }
            self.open.insert(thread, entry);
            return None;
        }
        self.counts.broken += 1;
        // The parts before this one belonged to an entry that never ended.
        if fresh {
            return None;
        }
        let entry = complete(&part)?;
        self.counts.entries += 1;
        Some(entry)
    }
}

/// The entry when it is one whole JSON object.
fn complete(entry: &[u8]) -> Option<Json> {
    if !entry.starts_with(b"{") || !entry.ends_with(b"}") {
        return None;
    }
    serde_json::from_slice(entry).ok()
}

/// Writes blocks as the device does, for the tests.
#[cfg(test)]
pub(crate) mod testing {
    use super::*;

    const COLUMNS: [&str; 11] = [
        "time",
        "process",
        "thread",
        "message-type",
        "format-string",
        "backtrace",
        "subsystem",
        "category",
        "sender-image-path",
        "process-image-path",
        "message",
    ];

    #[derive(Default)]
    pub(crate) struct TapWriter {
        bytes: Vec<u8>,
        depth: usize,
    }

    impl TapWriter {
        fn word(&mut self, word: u16) {
            self.bytes.extend_from_slice(&word.to_le_bytes());
        }

        pub(crate) fn operation(&mut self, operation: u8, operand: u8) {
            self.word(u16::from_le_bytes([operand, operation]));
        }

        fn value(&mut self, value: &[u8]) {
            let bits: Vec<u8> = value.iter().flat_map(|byte| (0..8).rev().map(move |bit| byte >> bit & 1)).collect();
            let mut groups: Vec<u16> = bits
                .chunks(14)
                .map(|chunk| (0..14).fold(0, |group, bit| group << 1 | u16::from(*chunk.get(bit).unwrap_or(&0))))
                .collect();
            groups.truncate(groups.iter().rposition(|group| *group != 0).map_or(0, |last| last + 1));
            let Some((last, more)) = groups.split_last() else { return self.pushed(0xC000) };
            for group in more {
                self.word(0x8000 | group);
            }
            self.pushed(0xC000 | last);
        }

        fn pushed(&mut self, word: u16) {
            self.word(word);
            self.depth += 1;
        }

        fn null(&mut self) {
            self.operation(0x68, 0);
            self.depth += 1;
        }

        fn tuple(&mut self, count: usize) {
            if count < 0xFF {
                self.operation(0x69, count as u8);
            } else {
                let start = (self.depth - count) as u16;
                self.value(&start.to_le_bytes());
                self.operation(0x69, 0xFF);
                self.depth -= 1;
            }
            self.depth -= count - 1;
        }

        fn checkpoint(&mut self) {
            self.value(&(self.depth as u32).to_le_bytes());
            self.operation(0x6B, 1);
            self.depth -= 1;
        }

        /// The start of a stream: a reset and the log table.
        pub(crate) fn open() -> Self {
            let mut writer = Self::default();
            writer.operation(0x64, 1);
            writer.null();
            writer.null();
            writer.value(b"os-log\0");
            for name in COLUMNS {
                writer.value(&[name.as_bytes(), b"\0"].concat());
            }
            writer.tuple(COLUMNS.len());
            writer.operation(0x01, 0);
            writer.depth = 0;
            writer
        }

        /// One log line of CFNetwork's archive.
        pub(crate) fn line(&mut self, pid: Option<u32>, thread: u64, text: &[u8]) {
            self.checkpoint();
            // The process stays below the row and the row refers to it, as the device does with what repeats.
            match pid {
                Some(pid) => self.value(&pid.to_le_bytes()),
                None => self.null(),
            }
            self.value(b"device\0");
            self.tuple(2);
            self.value(&7u64.to_le_bytes());
            self.operation(0x05, 0);
            self.operation(0x65, 1);
            self.depth += 1;
            self.value(&thread.to_le_bytes());
            self.operation(0x65, 3);
            self.depth += 1;
            self.tuple(2);
            self.value(b"Default\0");
            self.value(b"%{public}s\0");
            self.null();
            self.value(b"com.apple.CFNetwork\0");
            self.value(b"HAR\0");
            self.null();
            self.null();
            self.value(&3u32.to_le_bytes());
            let start = self.depth;
            self.value(&(text.len() as u64).to_le_bytes());
            for piece in text.chunks(8) {
                self.value(piece);
            }
            self.tuple(self.depth - start);
            self.tuple(2);
            self.tuple(1);
            self.operation(0x02, 0);
            self.depth -= COLUMNS.len();
            self.operation(0x6A, 1);
            self.depth -= 1;
            self.checkpoint();
        }

        /// An entry as CFNetwork writes it, in as many lines as it takes.
        pub(crate) fn entry(&mut self, pid: u32, thread: u64, entry: &Json) {
            for part in entry.to_string().as_bytes().chunks(PART_BYTES) {
                self.line(Some(pid), thread, part);
            }
        }

        pub(crate) fn take(&mut self) -> Vec<u8> {
            std::mem::take(&mut self.bytes)
        }
    }

    pub(crate) fn entry(body: &str) -> Json {
        serde_json::json!({
            "startedDateTime": "2026-01-01T12:00:00Z",
            "request": {"method": "GET", "url": "https://example.com/path"},
            "response": {"status": 200, "content": {"text": body}},
        })
    }
}

#[cfg(test)]
mod tests {
    use super::testing::{TapWriter, entry};
    use super::*;

    const PID: u32 = 4_242;
    const OTHER: u32 = 731;

    #[test]
    fn only_the_entries_of_the_process_come_out() {
        let mut tap = TapWriter::open();
        tap.entry(OTHER, 1, &entry("private"));
        tap.entry(PID, 2, &entry("mine"));
        tap.line(None, 3, entry("private").to_string().as_bytes());
        let mut decoder = TapDecoder::new(PID);
        assert_eq!(decoder.read(&tap.take()).unwrap(), [entry("mine")]);
        assert_eq!(decoder.counts(), Counts { entries: 1, other_processes: 2, broken: 0 });
    }

    #[test]
    fn a_large_entry_is_joined_across_lines_blocks_and_threads() {
        let (large, small) = (entry(&"é{}\" ".repeat(20_000)), entry("between"));
        let text = large.to_string();
        assert!(text.len() > 2 * PART_BYTES);
        let mut tap = TapWriter::open();
        let mut parts = text.as_bytes().chunks(PART_BYTES);
        tap.line(Some(PID), 1, parts.next().unwrap());
        tap.line(Some(OTHER), 1, b"{\"private\":1}");
        tap.entry(PID, 2, &small);
        for part in parts {
            tap.line(Some(PID), 1, part);
        }
        let mut decoder = TapDecoder::new(PID);
        // The device cuts blocks wherever its buffer ends, also inside a value.
        let entries: Vec<Json> = tap.take().chunks(1_022).flat_map(|block| decoder.read(block).unwrap()).collect();
        assert_eq!(entries, [small, large]);
        assert_eq!(decoder.counts(), Counts { entries: 2, other_processes: 1, broken: 0 });
    }

    #[test]
    fn an_entry_that_never_ended_does_not_take_the_next_one_with_it() {
        let mut tap = TapWriter::open();
        let large = entry(&"a".repeat(PART_BYTES)).to_string();
        tap.line(Some(PID), 1, &large.as_bytes()[..PART_BYTES]);
        tap.entry(PID, 1, &entry("next"));
        tap.line(Some(PID), 1, b"{\"cut\":");
        let mut decoder = TapDecoder::new(PID);
        assert_eq!(decoder.read(&tap.take()).unwrap(), [entry("next")]);
        assert_eq!(decoder.counts(), Counts { entries: 1, other_processes: 0, broken: 2 });
    }

    #[test]
    fn an_entry_over_the_limit_is_dropped() {
        let mut tap = TapWriter::open();
        tap.entry(PID, 1, &entry(&"a".repeat(MAX_ENTRY_BYTES)));
        tap.entry(PID, 2, &entry("next"));
        let mut decoder = TapDecoder::new(PID);
        assert_eq!(decoder.read(&tap.take()).unwrap(), [entry("next")]);
        assert!(decoder.counts().broken >= 1);
    }

    #[test]
    fn a_stream_it_cannot_follow_is_an_error() {
        let read = |block: &[u8]| TapDecoder::new(PID).read(block).unwrap_err();
        assert_eq!(read(&[0x01]), Unreadable("a block ends in the middle of a word"));
        let one = |operation, operand| {
            let mut tap = TapWriter::default();
            tap.operation(operation, operand);
            tap.take()
        };
        assert_eq!(read(&one(0x7F, 0)), Unreadable("an operation is unknown"));
        assert_eq!(read(&one(0x02, 0)), Unreadable("a row is of an unknown table"));
        assert_eq!(read(&one(0x65, 0)), Unreadable("a reference leads nowhere"));
        assert_eq!(read(&one(0x69, 2)), Unreadable("the stack is empty"));
        // A checkpoint that says 5 on an empty stack.
        let mut block = vec![0x40, 0xC1];
        block.extend(one(0x6B, 1));
        assert_eq!(read(&block), Unreadable("the stack is out of step"));
    }

    #[test]
    fn a_stream_that_grows_without_end_is_an_error() {
        let mut nested = TapWriter::default();
        nested.operation(0x68, 0);
        for _ in 0..=MAX_NESTING {
            nested.operation(0x69, 1);
        }
        assert_eq!(TapDecoder::new(PID).read(&nested.take()).unwrap_err(), Unreadable("the tuples nest too deep"));
        // Each tuple holds the one before it 250 times, which takes no memory and no end of time to walk.
        let mut wide = TapWriter::default();
        wide.operation(0x68, 0);
        for _ in 0..4 {
            for _ in 0..250 {
                wide.operation(0x65, 0);
            }
            wide.operation(0x69, 250);
        }
        assert_eq!(TapDecoder::new(PID).read(&wide.take()).unwrap_err(), Unreadable("the stack holds too much"));
    }

    #[test]
    fn a_length_cut_inside_a_byte_is_read_whole() {
        // 0x0420 goes as the 14 bits 00100000 000001: the last two are the pad's.
        let text = format!(r#"{{"request":{{"url":"{}"}}}}"#, "a".repeat(0x0420 - 22));
        assert_eq!(text.len(), 0x0420);
        let mut writer = TapWriter::open();
        writer.line(Some(PID), 1, text.as_bytes());
        let mut decoder = TapDecoder::new(PID);
        assert_eq!(decoder.read(&writer.take()).unwrap(), [serde_json::from_str::<Json>(&text).unwrap()]);
        assert_eq!(decoder.counts(), Counts { entries: 1, ..Counts::default() });
    }
}
