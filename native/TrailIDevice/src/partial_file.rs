//! The host-side half of every transfer that lands in a file (file pull, log archive export): a private `.part`
//! file written through a byte-limited writer, renamed over the destination only when the transfer finished.
//!
//! The `.part` is created with `O_CREAT|O_EXCL|O_NOFOLLOW` and mode 0600, so a pre-planted file or symlink at the
//! predictable name is never followed or reused, and what the device sent is readable only by this user (on Windows, by
//! whoever may read the folder it is written to). A transfer that fails, exceeds its limit or is dropped removes its
//! partial file.

use std::fs::{File, OpenOptions};
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::task::{Context, Poll};

use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

use crate::generation::Failure;

/// `O_NOFOLLOW` of the host (the standard library does not export it; the value is fixed per platform ABI).
#[cfg(target_os = "macos")]
const O_NOFOLLOW: i32 = 0x0100;
#[cfg(all(target_os = "linux", any(target_arch = "aarch64", target_arch = "arm")))]
const O_NOFOLLOW: i32 = 0x8000;
#[cfg(all(target_os = "linux", not(any(target_arch = "aarch64", target_arch = "arm"))))]
const O_NOFOLLOW: i32 = 0x2_0000;

/// What a limited transfer shares with its caller: the bytes accepted so far and whether the limit was hit.
#[derive(Debug, Default)]
pub(crate) struct TransferCounter {
    written: AtomicU64,
    exceeded: AtomicBool,
}

impl TransferCounter {
    pub(crate) fn written(&self) -> u64 {
        self.written.load(Ordering::Relaxed)
    }

    pub(crate) fn exceeded(&self) -> bool {
        self.exceeded.load(Ordering::Relaxed)
    }
}

/// The error a transfer ends with when it would pass its byte limit.
#[derive(Debug)]
pub(crate) struct LimitExceeded {
    pub(crate) limit: u64,
}

impl std::fmt::Display for LimitExceeded {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "the transfer is larger than the {} byte limit", self.limit)
    }
}

impl std::error::Error for LimitExceeded {}

/// The failure told to the daemon for a transfer that passed its limit.
pub(crate) fn limit_failure(what: &str, limit: u64) -> Failure {
    ("other", format!("{what} is larger than the {limit} byte limit"))
}

/// A writer that accepts at most `limit` bytes, counting them. The byte that would pass the limit is refused with
/// a [`LimitExceeded`] I/O error and nothing of that write is kept.
pub(crate) struct LimitedWriter<W> {
    inner: W,
    limit: u64,
    counter: Arc<TransferCounter>,
}

impl<W> LimitedWriter<W> {
    pub(crate) fn new(inner: W, limit: u64) -> (Self, Arc<TransferCounter>) {
        let counter = Arc::new(TransferCounter::default());
        (Self { inner, limit, counter: counter.clone() }, counter)
    }

    pub(crate) fn into_inner(self) -> W {
        self.inner
    }

    fn admit(&self, length: usize) -> io::Result<()> {
        let written = self.counter.written();
        if written.saturating_add(length as u64) > self.limit {
            self.counter.exceeded.store(true, Ordering::Relaxed);
            return Err(io::Error::other(LimitExceeded { limit: self.limit }));
        }
        Ok(())
    }

    fn accepted(&self, length: usize) {
        self.counter.written.fetch_add(length as u64, Ordering::Relaxed);
    }
}

impl<W: Write> Write for LimitedWriter<W> {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        self.admit(buffer.len())?;
        let written = self.inner.write(buffer)?;
        self.accepted(written);
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

/// Blocking file writes behind the async interface the vendor's archive transfer wants. Chunks are small and the
/// target is a local file, and the library runs each generation on its own runtime, so a write never waits on the
/// device.
impl<W: Write + Unpin> AsyncWrite for LimitedWriter<W> {
    fn poll_write(self: Pin<&mut Self>, _context: &mut Context<'_>, buffer: &[u8]) -> Poll<io::Result<usize>> {
        Poll::Ready(self.get_mut().write(buffer))
    }

    fn poll_flush(self: Pin<&mut Self>, _context: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(self.get_mut().flush())
    }

    fn poll_shutdown(self: Pin<&mut Self>, _context: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(self.get_mut().flush())
    }
}

/// A `.part` file waiting to become `destination`. Dropping it without [`commit`](Self::commit) removes it.
pub(crate) struct PartialFile {
    file: Option<File>,
    partial: PathBuf,
    destination: PathBuf,
    committed: bool,
}

impl PartialFile {
    /// Creates `<destination>.part` (0600, exclusive, never through a symlink). A leftover from an earlier failed
    /// transfer is unlinked first; `unlink` removes a symlink itself, never its target.
    pub(crate) fn create(destination: &str) -> io::Result<Self> {
        let destination = PathBuf::from(destination);
        let mut partial = destination.clone().into_os_string();
        partial.push(".part");
        let partial = PathBuf::from(partial);
        let file = match Self::open_exclusive(&partial) {
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
                std::fs::remove_file(&partial)?;
                Self::open_exclusive(&partial)?
            }
            other => other?,
        };
        Ok(Self { file: Some(file), partial, destination, committed: false })
    }

    /// Windows gives a new file the access list of its folder, and a new file never goes through a link.
    #[cfg(windows)]
    fn open_exclusive(path: &Path) -> io::Result<File> {
        OpenOptions::new().write(true).create_new(true).open(path)
    }

    #[cfg(unix)]
    fn open_exclusive(path: &Path) -> io::Result<File> {
        OpenOptions::new().write(true).create_new(true).mode(0o600).custom_flags(O_NOFOLLOW).open(path)
    }

    #[cfg(test)]
    pub(crate) fn partial_path(&self) -> &Path {
        &self.partial
    }

    /// The file to write into (wrap it in a [`LimitedWriter`]).
    pub(crate) fn take_file(&mut self) -> File {
        self.file.take().expect("the partial file handle is taken once")
    }

    /// Flushes to disk and renames over the destination.
    pub(crate) fn commit(mut self, file: File) -> io::Result<()> {
        file.sync_all()?;
        drop(file);
        std::fs::rename(&self.partial, &self.destination)?;
        self.committed = true;
        Ok(())
    }
}

impl Drop for PartialFile {
    fn drop(&mut self) {
        if self.committed {
            return;
        }
        // No event sink here (a drop is an abnormal exit); a vanished file is the only silent outcome.
        if let Err(error) = std::fs::remove_file(&self.partial)
            && error.kind() != io::ErrorKind::NotFound
        {
            eprintln!("partial transfer file {} not removed on drop: {error}", self.partial.display());
        }
    }
}

/// Reads through to `inner` but fails as soon as the 32-bit big-endian payload length that follows `skip` bytes
/// announces more than `limit` bytes. This is how a vendor call that allocates `length` bytes up front is held to a
/// ceiling before the allocation happens: the length bytes never reach it.
#[derive(Debug)]
pub(crate) struct LengthGuardedReader<S> {
    inner: S,
    skip: usize,
    limit: u64,
    seen: usize,
    length: [u8; 4],
    exceeded: Arc<AtomicBool>,
}

impl<S> LengthGuardedReader<S> {
    /// `exceeded` is set when the announced length passes `limit`; the caller keeps its own handle to read it.
    pub(crate) fn new(inner: S, skip: usize, limit: u64, exceeded: Arc<AtomicBool>) -> Self {
        Self { inner, skip, limit, seen: 0, length: [0; 4], exceeded }
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for LengthGuardedReader<S> {
    fn poll_read(self: Pin<&mut Self>, context: &mut Context<'_>, buffer: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        // Never hand out more than the bytes up to the end of the length field in one read, so the check runs
        // before any payload byte is delivered.
        let boundary = this.skip + 4;
        let allowed = if this.seen < boundary { boundary - this.seen } else { usize::MAX };
        let mut scratch = [0u8; 8192];
        let wanted = allowed.min(buffer.remaining()).min(scratch.len());
        let mut chunk = ReadBuf::new(&mut scratch[..wanted]);
        match Pin::new(&mut this.inner).poll_read(context, &mut chunk) {
            Poll::Ready(Ok(())) => {}
            other => return other,
        }
        let received = chunk.filled();
        for (offset, byte) in received.iter().enumerate() {
            let position = this.seen + offset;
            if (this.skip..boundary).contains(&position) {
                this.length[position - this.skip] = *byte;
            }
        }
        let crossed = this.seen < boundary && this.seen + received.len() >= boundary;
        this.seen += received.len();
        if crossed {
            let announced = u64::from(u32::from_be_bytes(this.length));
            if announced > this.limit {
                this.exceeded.store(true, Ordering::Relaxed);
                return Poll::Ready(Err(io::Error::other(LimitExceeded { limit: this.limit })));
            }
        }
        buffer.put_slice(received);
        Poll::Ready(Ok(()))
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for LengthGuardedReader<S> {
    fn poll_write(self: Pin<&mut Self>, context: &mut Context<'_>, buffer: &[u8]) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.get_mut().inner).poll_write(context, buffer)
    }

    fn poll_flush(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_flush(context)
    }

    fn poll_shutdown(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_shutdown(context)
    }
}

#[cfg(test)]
mod tests {
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;

    use tokio::io::AsyncReadExt;

    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let directory = std::env::temp_dir().join(format!("trail-partial-{name}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&directory).unwrap();
        directory
    }

    #[test]
    fn limited_writer_keeps_up_to_the_limit_and_refuses_the_rest() {
        let (mut writer, counter) = LimitedWriter::new(Vec::new(), 4);
        Write::write_all(&mut writer, b"ab").unwrap();
        Write::write_all(&mut writer, b"cd").unwrap();
        assert_eq!(counter.written(), 4);
        let error = Write::write_all(&mut writer, b"e").unwrap_err();
        assert!(error.get_ref().is_some_and(|inner| inner.is::<LimitExceeded>()));
        assert!(counter.exceeded());
        assert_eq!(counter.written(), 4);
        assert_eq!(writer.inner, b"abcd");
    }

    #[test]
    fn partial_file_is_private_and_renamed_on_commit() {
        let directory = scratch("commit");
        let destination = directory.join("out.bin");
        let mut partial = PartialFile::create(destination.to_str().unwrap()).unwrap();
        let mut file = partial.take_file();
        file.write_all(b"data").unwrap();
        #[cfg(unix)]
        assert_eq!(std::fs::metadata(partial.partial_path()).unwrap().permissions().mode() & 0o777, 0o600);
        partial.commit(file).unwrap();
        assert_eq!(std::fs::read(&destination).unwrap(), b"data");
        assert!(!directory.join("out.bin.part").exists());
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn symlink_at_the_partial_name_is_replaced_not_followed() {
        let directory = scratch("symlink");
        let victim = directory.join("victim");
        std::fs::write(&victim, b"keep").unwrap();
        std::os::unix::fs::symlink(&victim, directory.join("out.bin.part")).unwrap();
        let destination = directory.join("out.bin");
        let mut partial = PartialFile::create(destination.to_str().unwrap()).unwrap();
        let mut file = partial.take_file();
        file.write_all(b"new").unwrap();
        partial.commit(file).unwrap();
        assert_eq!(std::fs::read(&victim).unwrap(), b"keep");
        assert_eq!(std::fs::read(&destination).unwrap(), b"new");
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn opening_through_a_symlink_is_refused() {
        let directory = scratch("nofollow");
        let victim = directory.join("victim");
        std::fs::write(&victim, b"keep").unwrap();
        let link = directory.join("link");
        std::os::unix::fs::symlink(&victim, &link).unwrap();
        // The raw open (no unlink-and-retry) must refuse the link: O_EXCL and O_NOFOLLOW both apply.
        assert!(PartialFile::open_exclusive(&link).is_err());
        assert_eq!(std::fs::read(&victim).unwrap(), b"keep");
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn dropping_an_uncommitted_partial_removes_it() {
        let directory = scratch("drop");
        let destination = directory.join("out.bin");
        let partial = PartialFile::create(destination.to_str().unwrap()).unwrap();
        let path = partial.partial_path().to_path_buf();
        assert!(path.exists());
        drop(partial);
        assert!(!path.exists());
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[tokio::test]
    async fn exceeding_the_limit_through_the_async_writer_removes_the_partial() {
        let directory = scratch("exceed");
        let destination = directory.join("out.bin");
        let mut partial = PartialFile::create(destination.to_str().unwrap()).unwrap();
        let path = partial.partial_path().to_path_buf();
        let (mut writer, counter) = LimitedWriter::new(partial.take_file(), 3);
        assert!(tokio::io::AsyncWriteExt::write_all(&mut writer, b"abcd").await.is_err());
        assert!(counter.exceeded());
        drop(writer);
        drop(partial);
        assert!(!path.exists());
        assert!(!destination.exists());
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[tokio::test]
    async fn length_guard_stops_an_oversized_announcement_before_the_payload() {
        // 2 preamble bytes, then a 4-byte big-endian length of 100, then payload.
        let mut stream = vec![9u8, 9, 0, 0, 0, 100];
        stream.extend(std::iter::repeat_n(7u8, 100));
        let exceeded = Arc::new(AtomicBool::new(false));
        let mut guarded = LengthGuardedReader::new(std::io::Cursor::new(stream), 2, 50, exceeded.clone());
        let mut preamble = [0u8; 2];
        guarded.read_exact(&mut preamble).await.unwrap();
        let mut length = [0u8; 4];
        assert!(guarded.read_exact(&mut length).await.is_err());
        assert!(exceeded.load(Ordering::Relaxed));
    }

    #[tokio::test]
    async fn length_guard_passes_a_payload_within_the_limit() {
        let mut stream = vec![9u8, 9, 0, 0, 0, 3];
        stream.extend_from_slice(b"xyz");
        let exceeded = Arc::new(AtomicBool::new(false));
        let mut guarded = LengthGuardedReader::new(std::io::Cursor::new(stream), 2, 50, exceeded.clone());
        let mut all = Vec::new();
        guarded.read_to_end(&mut all).await.unwrap();
        assert_eq!(all, [9, 9, 0, 0, 0, 3, b'x', b'y', b'z']);
        assert!(!exceeded.load(Ordering::Relaxed));
    }
}
