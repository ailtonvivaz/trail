//! Cuts the bytes of a log stream into lines of a bounded size.

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum FramedLine {
    Line(String),
    Oversized,
}

pub(super) struct LineFramer {
    maximum_line_bytes: usize,
    pending: Vec<u8>,
    discarding: bool,
}

impl LineFramer {
    pub(super) fn new(maximum_line_bytes: usize) -> Self {
        Self { maximum_line_bytes, pending: Vec::with_capacity(maximum_line_bytes.min(64 * 1_024)), discarding: false }
    }

    pub(super) fn consume(&mut self, bytes: &[u8], mut emit: impl FnMut(FramedLine)) {
        for &byte in bytes {
            if self.discarding {
                if byte == b'\n' {
                    self.discarding = false;
                    emit(FramedLine::Oversized);
                }
                continue;
            }
            if byte == b'\n' {
                if self.pending.last() == Some(&b'\r') {
                    self.pending.pop();
                }
                if !self.pending.is_empty() {
                    emit(FramedLine::Line(String::from_utf8_lossy(&self.pending).into_owned()));
                }
                self.pending.clear();
                continue;
            }
            self.pending.push(byte);
            if self.pending.len() > self.maximum_line_bytes {
                self.pending.clear();
                self.discarding = true;
            }
        }
    }

    pub(super) fn finish(&mut self) -> Option<FramedLine> {
        if self.discarding {
            self.discarding = false;
            return Some(FramedLine::Oversized);
        }
        if self.pending.last() == Some(&b'\r') {
            self.pending.pop();
        }
        let line =
            (!self.pending.is_empty()).then(|| FramedLine::Line(String::from_utf8_lossy(&self.pending).into_owned()));
        self.pending.clear();
        line
    }
}
