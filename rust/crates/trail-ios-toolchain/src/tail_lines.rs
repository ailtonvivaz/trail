use std::collections::VecDeque;

/// Keeps a bounded tail of completed UTF-8 lines without accumulating the whole stream.
pub(crate) struct BoundedTailLineCollector {
    maximum_lines: usize,
    maximum_line_bytes: usize,
    maximum_retained_bytes: usize,
    lines: VecDeque<String>,
    retained_bytes: usize,
    current: Vec<u8>,
    has_current_content: bool,
    discarding_current: bool,
    discarded: usize,
}

impl BoundedTailLineCollector {
    pub(crate) fn new(maximum_lines: usize, maximum_line_bytes: usize, maximum_retained_bytes: usize) -> Self {
        Self {
            maximum_lines,
            maximum_line_bytes,
            maximum_retained_bytes,
            lines: VecDeque::new(),
            retained_bytes: 0,
            current: Vec::new(),
            has_current_content: false,
            discarding_current: false,
            discarded: 0,
        }
    }

    pub(crate) fn discarded_line_count(&self) -> usize {
        self.discarded
    }

    pub(crate) fn into_lines(self) -> Vec<String> {
        self.lines.into()
    }

    pub(crate) fn consume(&mut self, bytes: &[u8]) {
        let limit = self.maximum_line_bytes.min(self.maximum_retained_bytes);
        let mut pieces = bytes.split(|byte| *byte == b'\n').peekable();
        while let Some(piece) = pieces.next() {
            if !piece.is_empty() {
                self.has_current_content = true;
                if !self.discarding_current {
                    if self.current.len() + piece.len() > limit {
                        self.discarding_current = true;
                        self.current.clear();
                    } else {
                        self.current.extend_from_slice(piece);
                    }
                }
            }
            if pieces.peek().is_some() {
                self.finish_current_line();
            }
        }
    }

    pub(crate) fn finish(&mut self) {
        if self.has_current_content {
            self.finish_current_line();
        }
    }

    fn finish_current_line(&mut self) {
        let bytes = std::mem::take(&mut self.current);
        self.has_current_content = false;
        if std::mem::take(&mut self.discarding_current) {
            self.discarded += 1;
            return;
        }
        let line = String::from_utf8_lossy(&bytes).into_owned();
        // Repairing invalid UTF-8 can make a line longer than it was read.
        if line.len() > self.maximum_line_bytes || line.len() > self.maximum_retained_bytes {
            self.discarded += 1;
            return;
        }
        while self.lines.len() == self.maximum_lines || self.retained_bytes > self.maximum_retained_bytes - line.len() {
            let Some(oldest) = self.lines.pop_front() else { break };
            self.retained_bytes -= oldest.len();
            self.discarded += 1;
        }
        self.retained_bytes += line.len();
        self.lines.push_back(line);
    }
}

/// Retains a UTF-8 byte prefix while the caller keeps draining the stream.
pub(crate) struct BoundedUtf8Collector {
    maximum_bytes: usize,
    bytes: Vec<u8>,
}

impl BoundedUtf8Collector {
    pub(crate) fn new(maximum_bytes: usize) -> Self {
        Self { maximum_bytes, bytes: Vec::new() }
    }

    pub(crate) fn consume(&mut self, bytes: &[u8]) {
        let remaining = self.maximum_bytes - self.bytes.len();
        self.bytes.extend_from_slice(&bytes[..bytes.len().min(remaining)]);
    }

    pub(crate) fn into_string(self) -> String {
        String::from_utf8_lossy(&self.bytes).into_owned()
    }
}
