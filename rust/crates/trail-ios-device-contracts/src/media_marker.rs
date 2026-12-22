//! The client sessions this daemon started on one iPhone's media server and has not yet seen
//! stopped.
//!
//! A daemon killed with a stream open leaves its session running on the device for the session
//! timeout, holding the microphone. The marker survives the daemon, so the next open recognises such
//! an orphan as OURS and stops it; a stream whose client session is not in the marker belongs to
//! someone else (Device Hub, another Trail) and is never touched.
//!
//! One file per UDID under the daemon data directory, one lowercase UUID per line. Without a
//! directory the marker lives in memory only (tests).

use std::collections::{BTreeSet, HashSet};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use trail_logging::{Area, LogValue, Logger};
use uuid::Uuid;

static LOG: Logger = Logger::new(Area::Ios, "device-media-marker");

pub struct IosDeviceMediaMarker {
    file: Option<PathBuf>,
    /// The ids when there is no file; with one, the lock serializes its read-modify-write.
    memory: Mutex<HashSet<String>>,
}

impl IosDeviceMediaMarker {
    pub fn new(directory: Option<&Path>, udid: &str) -> Self {
        // A UDID is hex and dashes; anything else must not shape a path.
        let safe: String = udid.chars().filter(|character| character.is_alphanumeric() || *character == '-').collect();
        Self { file: directory.map(|directory| directory.join(format!("{safe}.media"))), memory: Mutex::default() }
    }

    /// The client session ids still marked, lowercase.
    pub fn ids(&self) -> HashSet<String> {
        let memory = self.memory.lock().unwrap_or_else(PoisonError::into_inner);
        match &self.file {
            Some(file) => read(file),
            None => memory.clone(),
        }
    }

    /// Marks `id` before its stream is asked for.
    pub fn add(&self, id: Uuid) {
        self.update(|ids| {
            ids.insert(id.to_string());
        });
    }

    /// Strikes `id` once the device is known to run none of its streams.
    pub fn remove(&self, id: Uuid) {
        self.update(|ids| {
            ids.remove(&id.to_string());
        });
    }

    fn update(&self, change: impl FnOnce(&mut HashSet<String>)) {
        let mut memory = self.memory.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(file) = &self.file else {
            change(&mut memory);
            return;
        };
        let mut current = read(file);
        change(&mut current);
        if let Err(error) = write(file, current) {
            // The orphan would go unrecognised next time; it still dies by its device-side timeout.
            LOG.debug(
                "device media marker could not be written",
                &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
            );
        }
    }
}

fn read(file: &Path) -> HashSet<String> {
    match std::fs::read_to_string(file) {
        Ok(text) => text
            .split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}'])
            .map(|line| line.trim().to_lowercase())
            .filter(|line| !line.is_empty())
            .collect(),
        Err(error) if error.kind() == ErrorKind::NotFound => HashSet::new(),
        Err(error) => {
            LOG.debug(
                "device media marker could not be read",
                &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
            );
            HashSet::new()
        }
    }
}

/// Replaces the file atomically; an empty set leaves no file.
fn write(file: &Path, ids: HashSet<String>) -> std::io::Result<()> {
    if ids.is_empty() {
        return match std::fs::remove_file(file) {
            Err(error) if error.kind() != ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        };
    }
    if let Some(parent) = file.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let sorted: BTreeSet<String> = ids.into_iter().collect();
    let mut text = sorted.into_iter().collect::<Vec<_>>().join("\n");
    text.push('\n');
    let partial = file.with_extension(format!("media.{}", Uuid::new_v4()));
    let written = std::fs::File::create(&partial)
        .and_then(|mut handle| handle.write_all(text.as_bytes()))
        .and_then(|()| std::fs::rename(&partial, file));
    if written.is_err()
        && let Err(error) = std::fs::remove_file(&partial)
    {
        LOG.debug(
            "device media marker partial file could not be removed",
            &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
        );
    }
    written
}
