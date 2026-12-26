//! Small UTF-8 text files the CLI and the MCP server hand to the daemon (a Scenario, a batch, an env
//! file). What is a readable file is decided here, once, with a clear message instead of a read of
//! something that is not a small text file.

use std::path::Path;

use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Client, "text-file");

pub struct TrailTextFile;

impl TrailTextFile {
    /// The same ceiling as a Scenario's text, checked before the file is read into memory.
    pub const MAXIMUM_BYTES: u64 = 1_048_576;

    /// The text of `file`, or why it is not one. `label` is how the caller names the file in a message
    /// (the path as typed).
    pub fn read(file: &Path, label: &str) -> Result<String, String> {
        read(file, label)
    }
}

fn read(file: &Path, label: &str) -> Result<String, String> {
    if label.is_empty() {
        return Err("The file path is empty.".to_owned());
    }
    let unreadable = |error: std::io::Error| {
        LOG.debug("A text file could not be read.", &[("error", LogValue::private(&error))]);
        let reason = if error.kind() == std::io::ErrorKind::NotFound {
            "the file does not exist"
        } else {
            "the file is not readable"
        };
        format!("Cannot read {label}: {reason}.")
    };
    // Through symbolic links: a linked file reads as the file it points to.
    let metadata = std::fs::metadata(file).map_err(unreadable)?;
    if !metadata.is_file() {
        return Err(format!("{label} is not a regular file."));
    }
    let limit = TrailTextFile::MAXIMUM_BYTES;
    let too_large = |size: u64| format!("{label} is {size} bytes; the limit is {limit} bytes.");
    if metadata.len() > TrailTextFile::MAXIMUM_BYTES {
        return Err(too_large(metadata.len()));
    }
    let data = std::fs::read(file).map_err(unreadable)?;
    // The size can change between the check and the read.
    if data.len() as u64 > TrailTextFile::MAXIMUM_BYTES {
        return Err(too_large(data.len() as u64));
    }
    String::from_utf8(data).map_err(|error| {
        let (line, column) = position(error.as_bytes(), error.utf8_error().valid_up_to());
        format!("{label}:{line}:{column}: The file is not valid UTF-8 text.")
    })
}

/// Line and column (from 1, in characters) of the byte at `offset`; what precedes it is UTF-8.
fn position(data: &[u8], offset: usize) -> (usize, usize) {
    let before = String::from_utf8_lossy(data.get(..offset).unwrap_or(data));
    let line = before.matches('\n').count() + 1;
    let column = before.rsplit('\n').next().map_or(0, |last| last.chars().count()) + 1;
    (line, column)
}
