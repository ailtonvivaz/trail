use std::fmt;
use std::fs::{DirBuilder, File, OpenOptions};
use std::io::{self, ErrorKind};
use std::os::unix::fs::{FileExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

/// The single-frame mmap contract shared with the injected iOS camera hook (`TrailCameraFrame.h`).
///
/// The arena is updated in place and only grows. A guest process may keep the file mapped for its
/// whole life, so replacing or shrinking it would invalidate mapped pages. Publication writes the
/// payload first and the sequence-bearing header last.
#[derive(Debug)]
pub struct CameraFrameArena {
    file_path: PathBuf,
    /// Held across every descriptor operation and sequence read and update.
    lock: Mutex<()>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CameraFrameHeader {
    pub width: usize,
    pub height: usize,
    pub bytes_per_row: usize,
    pub sequence: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CameraArenaFrame {
    pub header: CameraFrameHeader,
    pub bgra: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CameraArenaError {
    InvalidGeometry { width: usize, height: usize },
    InvalidPayload { expected: usize, actual: usize },
    SizeOverflow,
    OpenFailed { path: String, errno: i32 },
    StatFailed { path: String, errno: i32 },
    ResizeFailed { path: String, errno: i32 },
    ReadFailed { path: String, errno: i32 },
    WriteFailed { path: String, errno: i32 },
}

impl fmt::Display for CameraArenaError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let system = |f: &mut fmt::Formatter<'_>, case: &str, path: &str, errno: i32| {
            write!(f, "{case}(path: \"{path}\", errno: {errno})")
        };
        match self {
            Self::InvalidGeometry { width, height } => write!(f, "invalidGeometry(width: {width}, height: {height})"),
            Self::InvalidPayload { expected, actual } => {
                write!(f, "invalidPayload(expected: {expected}, actual: {actual})")
            }
            Self::SizeOverflow => f.write_str("sizeOverflow"),
            Self::OpenFailed { path, errno } => system(f, "openFailed", path, *errno),
            Self::StatFailed { path, errno } => system(f, "statFailed", path, *errno),
            Self::ResizeFailed { path, errno } => system(f, "resizeFailed", path, *errno),
            Self::ReadFailed { path, errno } => system(f, "readFailed", path, *errno),
            Self::WriteFailed { path, errno } => system(f, "writeFailed", path, *errno),
        }
    }
}

impl std::error::Error for CameraArenaError {}

struct Layout {
    bytes_per_row: usize,
    payload_bytes: usize,
    total_bytes: usize,
}

impl CameraFrameArena {
    pub const HEADER_BYTE_COUNT: usize = 32;
    /// "TMFR"
    pub const MAGIC: u32 = 0x544D_4652;
    pub const VERSION: u32 = 1;
    pub const MAXIMUM_DIMENSION: usize = 4_096;

    pub fn new(file_path: impl Into<PathBuf>) -> Self {
        Self { file_path: file_path.into(), lock: Mutex::new(()) }
    }

    pub fn file_path(&self) -> &Path {
        &self.file_path
    }

    /// Ensures capacity for a geometry without replacing or shrinking the file. The existing
    /// payload, header and sequence stay: a new geometry becomes visible to the guest only when
    /// [`publish`](Self::publish) writes a complete matching payload.
    pub fn reserve(&self, width: usize, height: usize) -> Result<u32, CameraArenaError> {
        let _held = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        let layout = layout(width, height)?;
        let file = self.open_for_writing()?;
        let sequence = self.read_header(&file)?.map_or(0, |header| header.sequence);
        self.grow_if_needed(&file, layout.total_bytes)?;
        Ok(sequence)
    }

    /// Publishes one BGRA frame. The payload lands first; the new sequence is visible only after
    /// the full frame has been written.
    pub fn publish(&self, width: usize, height: usize, bgra: &[u8]) -> Result<u32, CameraArenaError> {
        let _held = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        let layout = layout(width, height)?;
        if bgra.len() != layout.payload_bytes {
            return Err(CameraArenaError::InvalidPayload { expected: layout.payload_bytes, actual: bgra.len() });
        }
        let file = self.open_for_writing()?;
        let previous = self.read_header(&file)?.map_or(0, |header| header.sequence);
        let sequence = next_sequence(previous);
        self.grow_if_needed(&file, layout.total_bytes)?;
        self.write_all(&file, bgra, Self::HEADER_BYTE_COUNT as u64)?;
        let header = encode_header(width, height, layout.bytes_per_row, sequence);
        self.write_all(&file, &header, 0)?;
        Ok(sequence)
    }

    pub fn current_header(&self) -> Result<Option<CameraFrameHeader>, CameraArenaError> {
        let _held = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        match self.open_for_reading()? {
            Some(file) => self.read_header(&file),
            None => Ok(None),
        }
    }

    /// Copies the currently published frame. An absent file or an incomplete header is `None`;
    /// descriptor failures stay errors.
    pub fn current_frame(&self) -> Result<Option<CameraArenaFrame>, CameraArenaError> {
        let _held = self.lock.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(file) = self.open_for_reading()? else { return Ok(None) };
        let Some(header) = self.read_header(&file)? else { return Ok(None) };
        let (Some(minimum), Some(payload_bytes)) =
            (header.width.checked_mul(4), header.bytes_per_row.checked_mul(header.height))
        else {
            return Ok(None);
        };
        // The header is read from a file another process maps: only a tight row stride inside the
        // dimension bounds decides an allocation.
        if header.bytes_per_row != minimum || payload_bytes == 0 {
            return Ok(None);
        }
        let mut bgra = vec![0_u8; payload_bytes];
        match file.read_exact_at(&mut bgra, Self::HEADER_BYTE_COUNT as u64) {
            Ok(()) => Ok(Some(CameraArenaFrame { header, bgra })),
            Err(error) if error.kind() == ErrorKind::UnexpectedEof => Ok(None),
            Err(error) => Err(CameraArenaError::ReadFailed { path: self.path_text(), errno: errno(&error) }),
        }
    }

    pub fn decode_header(data: &[u8]) -> Option<CameraFrameHeader> {
        let header = data.get(..Self::HEADER_BYTE_COUNT)?;
        let mut words = [0_u32; 8];
        for (word, bytes) in words.iter_mut().zip(header.as_chunks::<4>().0) {
            *word = u32::from_le_bytes(*bytes);
        }
        let [magic, version, width, height, bytes_per_row, sequence, ..] = words;
        let maximum = Self::MAXIMUM_DIMENSION as u32;
        let valid = magic == Self::MAGIC
            && version == Self::VERSION
            && width > 0
            && height > 0
            && bytes_per_row > 0
            && sequence > 0
            && width <= maximum
            && height <= maximum;
        valid.then_some(CameraFrameHeader {
            width: width as usize,
            height: height as usize,
            bytes_per_row: bytes_per_row as usize,
            sequence,
        })
    }

    fn path_text(&self) -> String {
        self.file_path.display().to_string()
    }

    fn create_parent(&self) -> Result<(), CameraArenaError> {
        let Some(parent) = self.file_path.parent() else { return Ok(()) };
        DirBuilder::new()
            .recursive(true)
            .create(parent)
            .map_err(|error| CameraArenaError::OpenFailed { path: self.path_text(), errno: errno(&error) })
    }

    fn open_for_writing(&self) -> Result<File, CameraArenaError> {
        self.create_parent()?;
        OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o644)
            .open(&self.file_path)
            .map_err(|error| CameraArenaError::OpenFailed { path: self.path_text(), errno: errno(&error) })
    }

    fn open_for_reading(&self) -> Result<Option<File>, CameraArenaError> {
        self.create_parent()?;
        match File::open(&self.file_path) {
            Ok(file) => Ok(Some(file)),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(CameraArenaError::OpenFailed { path: self.path_text(), errno: errno(&error) }),
        }
    }

    fn read_header(&self, file: &File) -> Result<Option<CameraFrameHeader>, CameraArenaError> {
        let mut data = [0_u8; Self::HEADER_BYTE_COUNT];
        match file.read_at(&mut data, 0) {
            Ok(Self::HEADER_BYTE_COUNT) => Ok(Self::decode_header(&data)),
            Ok(_) => Ok(None),
            Err(error) => Err(CameraArenaError::ReadFailed { path: self.path_text(), errno: errno(&error) }),
        }
    }

    fn grow_if_needed(&self, file: &File, byte_count: usize) -> Result<(), CameraArenaError> {
        let size = file
            .metadata()
            .map_err(|error| CameraArenaError::StatFailed { path: self.path_text(), errno: errno(&error) })?
            .len();
        if size >= byte_count as u64 {
            return Ok(());
        }
        file.set_len(byte_count as u64)
            .map_err(|error| CameraArenaError::ResizeFailed { path: self.path_text(), errno: errno(&error) })
    }

    fn write_all(&self, file: &File, data: &[u8], offset: u64) -> Result<(), CameraArenaError> {
        file.write_all_at(data, offset)
            .map_err(|error| CameraArenaError::WriteFailed { path: self.path_text(), errno: errno(&error) })
    }
}

fn errno(error: &io::Error) -> i32 {
    error.raw_os_error().unwrap_or(0)
}

/// Zero means "no frame" to the guest.
pub(crate) fn next_sequence(previous: u32) -> u32 {
    previous.wrapping_add(1).max(1)
}

fn layout(width: usize, height: usize) -> Result<Layout, CameraArenaError> {
    let maximum = CameraFrameArena::MAXIMUM_DIMENSION;
    if width == 0 || height == 0 || width > maximum || height > maximum {
        return Err(CameraArenaError::InvalidGeometry { width, height });
    }
    let bytes_per_row = width.checked_mul(4).ok_or(CameraArenaError::SizeOverflow)?;
    let payload_bytes = bytes_per_row.checked_mul(height).ok_or(CameraArenaError::SizeOverflow)?;
    let total_bytes =
        payload_bytes.checked_add(CameraFrameArena::HEADER_BYTE_COUNT).ok_or(CameraArenaError::SizeOverflow)?;
    Ok(Layout { bytes_per_row, payload_bytes, total_bytes })
}

/// Eight little-endian words: magic, version, width, height, bytes per row, sequence, pixel format
/// (0 is BGRA32) and a reserved one.
fn encode_header(width: usize, height: usize, bytes_per_row: usize, sequence: u32) -> [u8; 32] {
    // The dimensions are bounded by `layout`.
    let words = [
        CameraFrameArena::MAGIC,
        CameraFrameArena::VERSION,
        width as u32,
        height as u32,
        bytes_per_row as u32,
        sequence,
        0,
        0,
    ];
    let mut data = [0_u8; 32];
    for (bytes, word) in data.as_chunks_mut::<4>().0.iter_mut().zip(words) {
        *bytes = word.to_le_bytes();
    }
    data
}

#[cfg(test)]
#[path = "tests/camera_frame_arena.rs"]
mod tests;
