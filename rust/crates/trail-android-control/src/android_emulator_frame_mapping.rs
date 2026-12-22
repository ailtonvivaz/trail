//! The shared-memory transport of streamed frames (`ImageTransport` MMAP): Trail owns a file,
//! sizes it for the largest frame it asks for and passes its `file://` URL. The Emulator maps it
//! and writes each frame there; the frame message carries only the format. Measured against frames
//! in the message: −43% host CPU, 4× less memory.
//!
//! Trail reads the file instead of mapping it: a read and the Emulator's shared mapping go through
//! the same page cache, and mapping a file another process writes cannot be done in safe code.
//!
//! The Emulator may write the next frame while one is read (0.55% of frames under a scroll); the
//! next notification replaces it within a frame, so the last frame of any motion is whole.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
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
    file: Mutex<Option<File>>,
}

impl AndroidEmulatorFrameFile {
    /// Creates (truncating) `path` with `byte_count` bytes. The directory must exist.
    pub fn create(path: &Path, byte_count: usize) -> TrailResult<Self> {
        let path = std::path::absolute(path).map_err(|error| failure("open", path, &error))?;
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
        Ok(Self { path, byte_count, file: Mutex::new(Some(file)) })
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
    /// `file://` and the literal path. The Emulator strips the scheme and opens the rest as is, so
    /// a percent-encoded URL (`Application%20Support`, the app's own data folder) names a file that
    /// does not exist and every frame request fails.
    fn handle(&self) -> String {
        format!("file://{}", self.path.display())
    }

    fn byte_count(&self) -> usize {
        self.byte_count
    }

    fn read(&self, length: usize, pixels: &mut Vec<u8>) -> TrailResult<()> {
        let mut file = self.file.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(file) = file.as_mut().filter(|_| length <= self.byte_count) else {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android Emulator frame does not fit its shared mapping.",
            ));
        };
        pixels.resize(length, 0);
        file.seek(SeekFrom::Start(0))
            .and_then(|_| file.read_exact(pixels))
            .map_err(|error| failure("read", &self.path, &error))
    }

    fn remove(&self) -> bool {
        self.file.lock().unwrap_or_else(PoisonError::into_inner).take();
        Self::remove_file(&self.path)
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
