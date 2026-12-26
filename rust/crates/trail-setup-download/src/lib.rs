//! Resumable downloads of what a platform's setup installs, and the HTTP client behind them. A
//! download is held to its size and, when its source publishes one, its checksum.

mod files;

use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use futures_util::StreamExt;
use futures_util::stream::BoxStream;
use reqwest::Url;
use reqwest::header::{ACCEPT_ENCODING, RANGE};
use sha1::{Digest, Sha1};
use trail_logging::{Area, LogValue, Logger};

pub use crate::files::{is_out_of_space, remove_logged};

static LOG: Logger = Logger::new(Area::Daemon, "setup.download");

/// Why a download failed. `failure_class_name` is the raw name of the shared
/// `PlatformSetupFailureClass` the caller maps to (network, server, timeout, disk, unknown,
/// integrity); the detail is for the debug log only.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum PackageDownloadError {
    #[error("rejected URL on host {0}")]
    RejectedUrl(String),
    #[error("network: {detail}")]
    Network { detail: String },
    #[error("timeout")]
    Timeout,
    #[error("server answered {status_code}")]
    Server { status_code: u16 },
    #[error("disk: {detail}")]
    Disk { detail: String },
    #[error("integrity: {reason}")]
    Integrity { reason: String },
    #[error("unknown: {detail}")]
    Unknown { detail: String },
}

impl PackageDownloadError {
    pub fn failure_class_name(&self) -> &'static str {
        match self {
            Self::Network { .. } => "network",
            Self::Timeout => "timeout",
            Self::Server { .. } => "server",
            Self::Disk { .. } => "disk",
            Self::Integrity { .. } => "integrity",
            Self::RejectedUrl(_) | Self::Unknown { .. } => "unknown",
        }
    }

    /// Maps a disk error to a download error.
    pub fn from_io(error: &std::io::Error) -> Self {
        if is_out_of_space(error) {
            Self::Disk { detail: "no space left on device".to_owned() }
        } else {
            Self::Unknown { detail: error.kind().to_string() }
        }
    }

    /// Maps a transport error to a download error.
    pub fn from_http(error: &reqwest::Error) -> Self {
        if error.is_timeout() {
            Self::Timeout
        } else if error.is_connect() || error.is_request() || error.is_body() || error.is_decode() {
            Self::Network { detail: "connection failed".to_owned() }
        } else {
            Self::Unknown { detail: "HTTP client".to_owned() }
        }
    }
}

/// One request for a package, from `range_start` when the download resumes.
#[derive(Debug, Clone)]
pub struct PackageRequest {
    pub url: Url,
    pub range_start: Option<i64>,
}

pub type PackageBody = BoxStream<'static, Result<Vec<u8>, PackageDownloadError>>;

/// The status of a download response and its body, delivered in chunks.
pub struct PackageResponse {
    pub status_code: u16,
    pub body: PackageBody,
}

/// Opens one HTTP request. Dropping the response's body cancels the transfer.
#[async_trait]
pub trait PackageHttpTransport: Send + Sync {
    async fn open(&self, request: PackageRequest) -> Result<PackageResponse, PackageDownloadError>;
}

/// The production HTTP client: rustls with the host's certificate store.
#[derive(Debug, Clone, Copy, Default)]
pub struct ReqwestTransport;

const IDLE_TIMEOUT: Duration = Duration::from_secs(60);

/// A client whose failure to build is a [`PackageDownloadError`].
pub fn client(builder: reqwest::ClientBuilder) -> Result<reqwest::Client, PackageDownloadError> {
    builder.build().map_err(|error| {
        LOG.debug("HTTP client could not be built", &[("error", LogValue::error(&error))]);
        PackageDownloadError::Unknown { detail: "HTTP client".to_owned() }
    })
}

#[async_trait]
impl PackageHttpTransport for ReqwestTransport {
    async fn open(&self, request: PackageRequest) -> Result<PackageResponse, PackageDownloadError> {
        let client = client(reqwest::Client::builder().connect_timeout(IDLE_TIMEOUT).read_timeout(IDLE_TIMEOUT))?;
        let mut call = client.get(request.url).header(ACCEPT_ENCODING, "identity");
        if let Some(start) = request.range_start {
            call = call.header(RANGE, format!("bytes={start}-"));
        }
        let response = call.send().await.map_err(|error| PackageDownloadError::from_http(&error))?;
        let status_code = response.status().as_u16();
        let body = response
            .bytes_stream()
            .map(|piece| match piece {
                Ok(bytes) => Ok(bytes.to_vec()),
                Err(error) => Err(PackageDownloadError::from_http(&error)),
            })
            .boxed();
        Ok(PackageResponse { status_code, body })
    }
}

/// The bytes done and the total.
pub type DownloadProgress<'a> = dyn Fn(i64, i64) + Send + Sync + 'a;

/// Whether a downloader may ask this address for a package.
pub type PackageSource = fn(&Url) -> bool;

/// What to download, what it must weigh and hash to, and where it goes.
#[derive(Debug, Clone)]
pub struct PackageDownload {
    pub url: Url,
    pub expected_size: i64,
    /// `None` when the source publishes no checksum: who downloads then proves the file another way,
    /// by its signature.
    pub expected_sha1: Option<String>,
    pub partial_path: PathBuf,
    pub destination_path: PathBuf,
}

/// Downloads one package with HTTP Range resume, an incremental SHA-1 and a size check.
///
/// The partial file survives network failure, cancellation and a daemon restart; the next call
/// resumes from its length. A package that fails the size or SHA-1 check is deleted.
#[derive(Clone)]
pub struct PackageDownloader {
    transport: Arc<dyn PackageHttpTransport>,
    chunk_size: usize,
    source: PackageSource,
}

enum AttemptError {
    /// 416 or a useless partial: it is deleted and the download starts over.
    Restart {
        reason: &'static str,
        status_code: u16,
    },
    Failed(PackageDownloadError),
}

impl From<PackageDownloadError> for AttemptError {
    fn from(error: PackageDownloadError) -> Self {
        Self::Failed(error)
    }
}

/// The partial file being written. Dropped with bytes still buffered (a cancelled download), it
/// writes them: resume depends on the partial holding every byte received.
struct PartialWriter {
    file: File,
    path: PathBuf,
    buffer: Vec<u8>,
    hasher: Sha1,
    written: i64,
}

impl PartialWriter {
    fn flush(&mut self) -> Result<(), PackageDownloadError> {
        if self.buffer.is_empty() {
            return Ok(());
        }
        self.file.write_all(&self.buffer).map_err(|error| {
            LOG.debug(
                "Download write failed",
                &[("path", LogValue::private(self.path.display())), ("error", LogValue::error(&error))],
            );
            PackageDownloadError::from_io(&error)
        })?;
        self.hasher.update(&self.buffer);
        self.written += length(&self.buffer);
        self.buffer.clear();
        Ok(())
    }

    async fn synchronize(&self) {
        let synced = match self.file.try_clone() {
            Ok(file) => blocking(move || file.sync_all()).await,
            Err(error) => Err(error),
        };
        if let Err(error) = synced {
            LOG.debug(
                "Download could not be synchronized to disk",
                &[("path", LogValue::private(self.path.display())), ("error", LogValue::error(&error))],
            );
        }
    }
}

impl Drop for PartialWriter {
    fn drop(&mut self) {
        // The failure is logged by `flush`; nobody is left to hand it to.
        if self.flush().is_err() {
            LOG.debug("Partial download not flushed on cancellation", &[]);
        }
    }
}

fn length(bytes: &[u8]) -> i64 {
    i64::try_from(bytes.len()).unwrap_or(i64::MAX)
}

async fn blocking<T: Send + 'static>(work: impl FnOnce() -> std::io::Result<T> + Send + 'static) -> std::io::Result<T> {
    tokio::task::spawn_blocking(work).await.map_err(std::io::Error::other)?
}

impl PackageDownloader {
    pub const DEFAULT_CHUNK_SIZE: usize = 1 << 20;

    /// Only addresses `source` accepts are asked.
    pub fn new(transport: Arc<dyn PackageHttpTransport>, chunk_size: usize, source: PackageSource) -> Self {
        Self { transport, chunk_size: chunk_size.max(1), source }
    }

    /// Downloads (or resumes) into the partial path, verifies it and moves it to the destination.
    /// Dropping the future keeps the partial.
    pub async fn download(
        &self,
        download: &PackageDownload,
        progress: &DownloadProgress<'_>,
    ) -> Result<PathBuf, PackageDownloadError> {
        if !(self.source)(&download.url) {
            return Err(PackageDownloadError::RejectedUrl(download.url.host_str().unwrap_or_default().to_owned()));
        }
        let partial = &download.partial_path;
        if let Some(parent) = partial.parent() {
            std::fs::create_dir_all(parent).map_err(|error| {
                LOG.debug(
                    "Download directory could not be created",
                    &[("path", LogValue::private(partial.display())), ("error", LogValue::error(&error))],
                );
                PackageDownloadError::from_io(&error)
            })?;
        }

        let mut restarted_from_zero = false;
        loop {
            let existing = file_size(partial);
            if existing > download.expected_size {
                discard(partial, "partial larger than expected");
                if file_size(partial) <= download.expected_size {
                    continue;
                }
                return Err(PackageDownloadError::Unknown { detail: "partial cannot be deleted".to_owned() });
            }
            match self.attempt(download, existing, progress).await {
                Ok(path) => return Ok(path),
                Err(AttemptError::Failed(error)) => return Err(error),
                // Only once, so a server that keeps answering 416 at offset 0 surfaces as an error
                // instead of looping.
                Err(AttemptError::Restart { reason, status_code }) => {
                    LOG.debug(
                        "Download restarts from zero",
                        &[("reason", LogValue::public(reason)), ("path", LogValue::private(partial.display()))],
                    );
                    if restarted_from_zero {
                        return Err(PackageDownloadError::Server { status_code });
                    }
                    restarted_from_zero = true;
                    discard(partial, reason);
                }
            }
        }
    }

    async fn attempt(
        &self,
        download: &PackageDownload,
        resume_from: i64,
        progress: &DownloadProgress<'_>,
    ) -> Result<PathBuf, AttemptError> {
        let partial = &download.partial_path;
        let expected = download.expected_size;
        let mut hasher = Sha1::new();
        let mut offset = resume_from;

        if offset > 0 {
            let (path, chunk_size) = (partial.clone(), self.chunk_size);
            hasher = blocking(move || hash_existing(&path, chunk_size)).await.map_err(|error| {
                LOG.debug(
                    "Partial download could not be read for hashing",
                    &[("path", LogValue::private(partial.display())), ("error", LogValue::error(&error))],
                );
                PackageDownloadError::from_io(&error)
            })?;
        }

        // A complete partial (killed between the last byte and the rename) needs no request.
        if offset == expected {
            progress(offset, expected);
            return Ok(finish(hasher, offset, download)?);
        }

        let request = PackageRequest { url: download.url.clone(), range_start: (offset > 0).then_some(offset) };
        let mut response = self.transport.open(request).await.inspect_err(|error| {
            LOG.debug(
                "Download request failed",
                &[("url", LogValue::private(&download.url)), ("error", LogValue::error(error))],
            );
        })?;

        match response.status_code {
            206 => {}
            200 => {
                if offset > 0 {
                    // The server ignored Range and sends the whole file: start over.
                    offset = 0;
                    hasher = Sha1::new();
                }
            }
            416 if offset > 0 => {
                return Err(AttemptError::Restart { reason: "416 to a Range request", status_code: 416 });
            }
            status_code @ 400..=599 => return Err(PackageDownloadError::Server { status_code }.into()),
            status => return Err(PackageDownloadError::Unknown { detail: format!("HTTP {status}") }.into()),
        }

        let file = open_for_writing(partial, offset).map_err(|error| {
            LOG.debug(
                "Partial download could not be opened",
                &[("path", LogValue::private(partial.display())), ("error", LogValue::error(&error))],
            );
            PackageDownloadError::from_io(&error)
        })?;
        let mut writer = PartialWriter {
            file,
            path: partial.clone(),
            buffer: Vec::with_capacity(self.chunk_size),
            hasher,
            written: offset,
        };
        progress(writer.written, expected);

        let mut received = offset;
        let outcome: Result<(), PackageDownloadError> = async {
            while let Some(piece) = response.body.next().await {
                let piece = piece?;
                received += length(&piece);
                writer.buffer.extend_from_slice(&piece);
                if received > expected {
                    writer.flush()?;
                    break;
                }
                if writer.buffer.len() >= self.chunk_size {
                    writer.flush()?;
                }
                progress(received, expected);
            }
            writer.flush()
        }
        .await;
        if let Err(error) = outcome {
            // Keep what arrived: the next run resumes from it.
            if let Err(flush_error) = writer.flush() {
                LOG.debug(
                    "Partial download could not be flushed after an interruption",
                    &[("path", LogValue::private(partial.display())), ("error", LogValue::error(&flush_error))],
                );
            }
            writer.synchronize().await;
            LOG.debug(
                "Download interrupted",
                &[
                    ("url", LogValue::private(&download.url)),
                    ("bytes", LogValue::public(writer.written)),
                    ("error", LogValue::error(&error)),
                ],
            );
            return Err(error.into());
        }
        writer.synchronize().await;
        let written = writer.written;
        let hasher = std::mem::take(&mut writer.hasher);
        drop(writer);

        if received > expected {
            discard(partial, "more bytes than expected");
            return Err(PackageDownloadError::Integrity { reason: "size".to_owned() }.into());
        }
        if written < expected {
            // The stream ended early without an error: treat as a dropped connection, keep the
            // partial.
            LOG.debug(
                "Download ended early",
                &[("bytes", LogValue::public(written)), ("expected", LogValue::public(expected))],
            );
            return Err(PackageDownloadError::Network { detail: "stream ended early".to_owned() }.into());
        }
        progress(written, expected);
        Ok(finish(hasher, written, download)?)
    }
}

fn finish(hasher: Sha1, written: i64, download: &PackageDownload) -> Result<PathBuf, PackageDownloadError> {
    let PackageDownload { partial_path: partial, destination_path: destination, .. } = download;
    if written != download.expected_size {
        discard(partial, "size mismatch");
        return Err(PackageDownloadError::Integrity { reason: "size".to_owned() });
    }
    let digest: String = hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
    if download.expected_sha1.as_ref().is_some_and(|expected| digest != expected.to_lowercase()) {
        discard(partial, "SHA-1 mismatch");
        return Err(PackageDownloadError::Integrity { reason: "sha1".to_owned() });
    }
    let moved = destination
        .parent()
        .map_or(Ok(()), std::fs::create_dir_all)
        .and_then(|()| std::fs::rename(partial, destination));
    moved.map_err(|error| {
        LOG.debug(
            "Verified download could not be moved",
            &[
                ("from", LogValue::private(partial.display())),
                ("to", LogValue::private(destination.display())),
                ("error", LogValue::error(&error)),
            ],
        );
        PackageDownloadError::from_io(&error)
    })?;
    Ok(destination.clone())
}

/// How much of a download is on disk; zero when nothing is.
pub fn file_size(path: &Path) -> i64 {
    match std::fs::metadata(path) {
        Ok(metadata) => i64::try_from(metadata.len()).unwrap_or(i64::MAX),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => 0,
        Err(error) => {
            LOG.debug(
                "Download file size unreadable",
                &[("path", LogValue::private(path.display())), ("error", LogValue::error(&error))],
            );
            0
        }
    }
}

fn discard(path: &Path, reason: &'static str) {
    remove_logged(path, &LOG, "Partial download could not be deleted", reason);
}

fn hash_existing(path: &Path, chunk_size: usize) -> std::io::Result<Sha1> {
    let mut file = File::open(path)?;
    let mut hasher = Sha1::new();
    let mut buffer = vec![0; chunk_size];
    loop {
        match file.read(&mut buffer) {
            Ok(0) => return Ok(hasher),
            Ok(count) => hasher.update(&buffer[..count]),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
}

/// Opens the partial for appending at `length` (creating or truncating it as needed).
fn open_for_writing(path: &Path, length: i64) -> std::io::Result<File> {
    let mut file = OpenOptions::new().write(true).create(true).truncate(false).open(path)?;
    let length = u64::try_from(length).map_err(std::io::Error::other)?;
    file.set_len(length)?;
    file.seek(SeekFrom::Start(length))?;
    Ok(file)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Wire(Vec<u8>);

    #[async_trait]
    impl PackageHttpTransport for Wire {
        async fn open(&self, _: PackageRequest) -> Result<PackageResponse, PackageDownloadError> {
            let body = futures_util::stream::iter([Ok(self.0.clone())]).boxed();
            Ok(PackageResponse { status_code: 200, body })
        }
    }

    fn download(folder: &Path, expected_size: i64) -> PackageDownload {
        PackageDownload {
            url: Url::parse("https://example.com/setup.exe").unwrap(),
            expected_size,
            expected_sha1: None,
            partial_path: folder.join("setup.exe.part"),
            destination_path: folder.join("setup.exe"),
        }
    }

    #[tokio::test]
    async fn without_a_checksum_the_size_still_decides() {
        let folder = tempfile::tempdir().unwrap();
        let downloader = PackageDownloader::new(Arc::new(Wire(b"setup".to_vec())), 4, |_| true);
        let whole = downloader.download(&download(folder.path(), 5), &|_, _| {}).await.unwrap();
        assert_eq!(std::fs::read(whole).unwrap(), b"setup");
        let error = downloader.download(&download(folder.path(), 4), &|_, _| {}).await.unwrap_err();
        assert_eq!(error, PackageDownloadError::Integrity { reason: "size".to_owned() });
    }

    #[tokio::test]
    async fn an_address_the_source_refuses_is_never_asked() {
        let folder = tempfile::tempdir().unwrap();
        let downloader = PackageDownloader::new(Arc::new(Wire(Vec::new())), 4, |_| false);
        let error = downloader.download(&download(folder.path(), 5), &|_, _| {}).await.unwrap_err();
        assert_eq!(error, PackageDownloadError::RejectedUrl("example.com".to_owned()));
    }
}
