use crate::line::format_line;
use crate::{LogEntry, LogSink};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// How much this process writes before it looks at the file itself again, to notice that another
/// process rotated it or filled it.
const RECHECK_INTERVAL: u64 = 256 * 1024;

/// `<process>.log`, or `<process>.dev.log` when the process reveals private values, so a release
/// diagnostics archive can leave it out by its name alone.
pub fn log_file_name(process: &str, revealing: bool) -> String {
    if revealing { format!("{process}.dev.log") } else { format!("{process}.log") }
}

/// Whether a file of the log folder was written by a process that reveals private values:
/// `<process>.dev.log` or its rotated `<process>.dev.log.1`.
pub fn is_revealing_file_name(name: &str) -> bool {
    name.ends_with(".dev.log") || name.ends_with(".dev.log.1")
}

/// Trail's own log file: `<data folder>/logs/<process>.log`.
///
/// It takes every level, so what happened on a user's machine can be read after the fact; the
/// platform log starts at `notice` and forgets. It is bounded: when the file passes
/// `maximum_bytes` it becomes `<process>.log.1` (replacing the previous one) and a new file starts,
/// so a process never holds more than twice the limit.
///
/// Several processes may write the same file (every CLI invocation writes `cli.log`). Each line is
/// one write on a file opened for appending, which the system keeps whole, and rotation happens
/// under an exclusive lock on a file beside the log.
///
/// A logger must never take its process down: a failure to open or write is reported once on
/// standard error and the line is dropped.
pub struct FileLogSink {
    path: PathBuf,
    process: String,
    maximum_bytes: u64,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    file: Option<File>,
    /// The file's size as this process last knew it: its size when opened plus what this process
    /// wrote. Another writer makes it an underestimate, which `RECHECK_INTERVAL` bounds.
    known_bytes: u64,
    bytes_since_check: u64,
    /// Rotation failed (a `.1` this user cannot remove): the file keeps growing and rotation is
    /// tried again only at the next recheck, not on every line.
    rotation_blocked: bool,
    reported_failure: bool,
}

impl FileLogSink {
    pub const DEFAULT_MAXIMUM_BYTES: u64 = 20 * 1024 * 1024;

    pub fn new(logs_directory: &Path, process: &str, revealing: bool, maximum_bytes: u64) -> Self {
        Self {
            path: logs_directory.join(log_file_name(process, revealing)),
            process: process.to_owned(),
            maximum_bytes: maximum_bytes.max(1),
            state: Mutex::default(),
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn rotated_path(&self) -> PathBuf {
        self.beside(".1")
    }

    fn beside(&self, suffix: &str) -> PathBuf {
        let mut name = self.path.clone().into_os_string();
        name.push(suffix);
        name.into()
    }

    fn open(&self, state: &mut State) -> bool {
        if state.file.is_some() {
            return true;
        }
        if self.path.parent().is_some_and(|folder| fs::create_dir_all(folder).is_err()) {
            self.report("create the folder of", state);
            return false;
        }
        match open_for_appending(&self.path) {
            Ok(file) => {
                state.known_bytes = file.metadata().map_or(0, |metadata| metadata.len());
                state.bytes_since_check = 0;
                state.file = Some(file);
                true
            }
            Err(_) => {
                self.report("open", state);
                false
            }
        }
    }

    /// Re-reads the file's real state and rotates when the line would not fit. Runs under the
    /// rotation lock, so two processes at the limit rotate once, not twice.
    fn rotate_if_needed(&self, state: &mut State, incoming: u64) {
        let lock = open_for_appending(&self.beside(".lock")).ok().filter(|lock| lock.lock().is_ok());

        // Another process may have rotated: this file is then the `.1` one.
        if state.file.as_ref().is_some_and(|file| is_same_file(file, &self.path)) {
            if let Some(Ok(metadata)) = state.file.as_ref().map(File::metadata) {
                state.known_bytes = metadata.len();
            }
            state.bytes_since_check = 0;
        } else {
            state.file = None;
            if !self.open(state) {
                return;
            }
        }
        if state.known_bytes + incoming > self.maximum_bytes && state.known_bytes > 0 {
            state.file = None;
            let rotated = self.rotated_path();
            let moved = match fs::remove_file(&rotated) {
                Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
                _ => fs::rename(&self.path, &rotated),
            };
            state.rotation_blocked = moved.is_err();
            if state.rotation_blocked {
                self.report("rotate", state);
            }
        }
        // Closing the file releases the lock.
        drop(lock);
    }

    fn report(&self, action: &str, state: &mut State) {
        if !state.reported_failure {
            state.reported_failure = true;
            eprintln!(
                "trail: could not {action} the log file at {}; some lines may be missing from it.",
                self.path.display()
            );
        }
    }
}

impl LogSink for FileLogSink {
    fn write(&self, entry: &LogEntry) {
        let line = format_line(entry, &self.process, std::process::id());
        let bytes = line.len() as u64;
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if !self.open(&mut state) {
            return;
        }
        if (!state.rotation_blocked && state.known_bytes + bytes > self.maximum_bytes)
            || state.bytes_since_check >= RECHECK_INTERVAL
        {
            self.rotate_if_needed(&mut state, bytes);
            if !self.open(&mut state) {
                return;
            }
        }
        match state.file.as_mut().map(|file| file.write_all(line.as_bytes())) {
            Some(Ok(())) => {
                state.known_bytes += bytes;
                state.bytes_since_check += bytes;
            }
            _ => {
                self.report("write", &mut state);
                state.file = None;
            }
        }
    }
}

fn open_for_appending(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.append(true).create(true);
    // A log can name devices and paths of this user; nobody else reads it.
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

fn is_same_file(file: &File, path: &Path) -> bool {
    let held = file.try_clone().and_then(same_file::Handle::from_file);
    matches!((held, same_file::Handle::from_path(path)), (Ok(held), Ok(named)) if held == named)
}
