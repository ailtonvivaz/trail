//! The shared-memory transport of streamed frames (`ImageTransport` MMAP): Trail owns a file,
//! sizes it for the largest frame it asks for and passes its `file://` URL. The Emulator maps it
//! and writes each frame there; the frame message carries only the format. Measured against frames
//! in the message: −43% host CPU, 4× less memory.
//!
//! Trail reads the file instead of mapping it: a read and the Emulator's shared mapping go through
//! the same page cache, and mapping a file another process writes cannot be done in safe code.
//!
//! The file at the path is not always the one Trail made: on Windows the Emulator puts its own there,
//! sized to the frame. Each read follows it.
//!
//! The Emulator may write the next frame while one is read (0.55% of frames under a scroll); the
//! next notification replaces it within a frame, so the last frame of any motion is whole.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_host::{FileIdentity, file_identity, open_file_identity};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Android, "stream");

/// Where the Emulator writes streamed frames and Trail reads them.
pub trait AndroidEmulatorFrameBuffer: Send + Sync {
    /// The handle the Emulator takes in `ImageTransport.handle`.
    fn handle(&self) -> String;
    fn byte_count(&self) -> usize;
    /// Replaces `pixels` with the first `length` bytes of the latest frame. `length` past the
    /// buffer's size is a frame that does not fit it.
    fn read(&self, length: usize, pixels: &mut Vec<u8>) -> TrailResult<()>;
    /// Releases and deletes the file. Returns whether it is gone (absence proof for teardown).
    fn remove(&self) -> bool;
}

/// A frame buffer in a file only the user can read.
#[derive(Debug)]
pub struct AndroidEmulatorFrameFile {
    path: PathBuf,
    byte_count: usize,
    frames: Mutex<Option<OpenFrames>>,
}

/// The file the frames are read from, and which one it is.
#[derive(Debug)]
struct OpenFrames {
    file: File,
    identity: FileIdentity,
}

impl OpenFrames {
    fn new(file: File) -> std::io::Result<Self> {
        Ok(Self { identity: open_file_identity(&file)?, file })
    }

    /// Opens the file at `path` when another took the place of this one. Only a plain file does: what a
    /// link leads to is not what the folder holds.
    fn follow(&mut self, path: &Path) -> std::io::Result<()> {
        let current = match file_identity(path) {
            Ok(current) => current,
            // Between one file and the next: the last frame is still in this one.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error),
        };
        if !current.is_file || current.is_same_file(&self.identity) {
            return Ok(());
        }
        let replacement = Self::new(File::open(path)?)?;
        if replacement.identity.is_same_file(&current) {
            LOG.debug(
                "android_emulator_frame_mapping_followed",
                &[("path", LogValue::private(path.display())), ("bytes", LogValue::public(current.length))],
            );
            *self = replacement;
        }
        Ok(())
    }
}

impl AndroidEmulatorFrameFile {
    /// Creates `path` afresh with `byte_count` bytes. The directory must exist.
    ///
    /// On Windows a file the Emulator still holds from the last stream cannot be removed: the new one
    /// then takes a name beside it, and the next stream removes what was left.
    pub fn create(path: &Path, byte_count: usize) -> TrailResult<Self> {
        let path = std::path::absolute(path).map_err(|error| failure("open", path, &error))?;
        remove_siblings(&path);
        let path = if Self::remove_file(&path) { path } else { sibling(&path) };
        trail_host::secure_fs::write_private_file(&path, &[]).map_err(|error| match error {
            trail_host::HostError::Io { source, .. } => failure("open", &path, &source),
            other => failure("open", &path, &std::io::Error::other(other)),
        })?;
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&path)
            .map_err(|error| failure("open", &path, &error))?;
        file.set_len(byte_count as u64).map_err(|error| failure("ftruncate", &path, &error))?;
        let frames = OpenFrames::new(file).map_err(|error| failure("fstat", &path, &error))?;
        Ok(Self { path, byte_count, frames: Mutex::new(Some(frames)) })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Deletes a file left by an earlier generation or an inconclusive teardown.
    pub fn remove_file(path: &Path) -> bool {
        match std::fs::remove_file(path) {
            Ok(()) => true,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => true,
            Err(error) => {
                LOG.debug(
                    "android_emulator_frame_mapping_unlink_failed",
                    &[("path", LogValue::private(path.display())), ("cause", LogValue::private(&error))],
                );
                !path.exists()
            }
        }
    }
}

impl AndroidEmulatorFrameBuffer for AndroidEmulatorFrameFile {
    fn handle(&self) -> String {
        file_url(&self.path)
    }

    fn byte_count(&self) -> usize {
        self.byte_count
    }

    fn read(&self, length: usize, pixels: &mut Vec<u8>) -> TrailResult<()> {
        let mut frames = self.frames.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(frames) = frames.as_mut().filter(|_| length <= self.byte_count) else {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android Emulator frame does not fit its shared mapping.",
            ));
        };
        frames.follow(&self.path).map_err(|error| failure("follow", &self.path, &error))?;
        pixels.resize(length, 0);
        let mut file = &frames.file;
        file.seek(SeekFrom::Start(0))
            .and_then(|_| file.read_exact(pixels))
            .map_err(|error| failure("read", &self.path, &error))
    }

    fn remove(&self) -> bool {
        self.frames.lock().unwrap_or_else(PoisonError::into_inner).take();
        Self::remove_file(&self.path)
    }
}

/// `file://` and the literal path. The Emulator strips the scheme and opens the rest as is, so a
/// percent-encoded URL (`Application%20Support`, the app's own data folder) names a file that does not
/// exist and every frame request fails.
#[cfg(not(windows))]
fn file_url(path: &Path) -> String {
    format!("file://{}", path.display())
}

/// A URL as Windows writes one (`file:///C:/…`): the Emulator reads it with `PathCreateFromUrlW`, which
/// takes escapes back and leaves other letters as they are.
#[cfg(windows)]
fn file_url(path: &Path) -> String {
    let path = path.display().to_string().replace('\\', "/");
    let mut url = String::from(if path.starts_with("//") { "file:" } else { "file:///" });
    for letter in path.chars() {
        match letter {
            ' ' | '#' | '%' | '^' | '`' | '{' | '}' => url.push_str(&format!("%{:02X}", u32::from(letter))),
            letter => url.push(letter),
        }
    }
    url
}

/// What the names beside `path` start with.
fn sibling_prefix(path: &Path) -> String {
    format!("{}~", path.file_stem().unwrap_or_default().to_string_lossy())
}

/// A name nothing has, beside `path`.
fn sibling(path: &Path) -> PathBuf {
    let extension = path.extension().unwrap_or_default().to_string_lossy();
    path.with_file_name(format!("{}{}.{extension}", sibling_prefix(path), uuid::Uuid::new_v4().simple()))
}

/// Removes what earlier streams left beside `path`. One the Emulator still holds stays for later.
fn remove_siblings(path: &Path) {
    let Some(folder) = path.parent() else { return };
    let prefix = sibling_prefix(path);
    let entries = match std::fs::read_dir(folder) {
        Ok(entries) => entries,
        Err(error) => {
            return LOG.debug(
                "android_emulator_frame_mapping_siblings_unreadable",
                &[("path", LogValue::private(folder.display())), ("cause", LogValue::private(&error))],
            );
        }
    };
    for entry in entries.flatten() {
        if entry.file_name().to_string_lossy().starts_with(&prefix) {
            AndroidEmulatorFrameFile::remove_file(&entry.path());
        }
    }
}

fn failure(call: &str, path: &Path, cause: &std::io::Error) -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The Android Emulator frame mapping could not be created.",
    )
    .retryable(true)
    .detail("operation", call)
    .detail("errno", cause.raw_os_error().unwrap_or_default().to_string())
    .detail("path", path.display().to_string())
}
