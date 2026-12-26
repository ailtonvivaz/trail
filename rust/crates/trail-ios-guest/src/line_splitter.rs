/// Splits a byte stream on newlines before decoding, so a character cut between two reads stays
/// whole. A line longer than the maximum is cut.
pub(crate) struct LineSplitter {
    pending: Vec<u8>,
    maximum_line_bytes: usize,
}

impl LineSplitter {
    pub(crate) fn new(maximum_line_bytes: usize) -> Self {
        Self { pending: Vec::new(), maximum_line_bytes }
    }

    pub(crate) fn push(&mut self, bytes: &[u8], mut line: impl FnMut(String)) {
        for &byte in bytes {
            if byte == b'\n' {
                line(String::from_utf8_lossy(&self.pending).into_owned());
                self.pending.clear();
            } else if self.pending.len() < self.maximum_line_bytes {
                self.pending.push(byte);
            }
        }
    }

    /// The line the stream did not end.
    pub(crate) fn flush(&mut self) -> Option<String> {
        if self.pending.is_empty() {
            return None;
        }
        let line = String::from_utf8_lossy(&self.pending).into_owned();
        self.pending.clear();
        Some(line)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_split_across_reads_stay_whole_and_long_ones_are_cut() {
        let mut splitter = LineSplitter::new(4);
        let mut lines = Vec::new();
        let text = "é\nabcdefg\ntail".as_bytes();
        splitter.push(&text[..1], |line| lines.push(line));
        splitter.push(&text[1..], |line| lines.push(line));
        assert_eq!(lines, ["é", "abcd"]);
        assert_eq!(splitter.flush().as_deref(), Some("tail"));
        assert_eq!(splitter.flush(), None);
    }
}
