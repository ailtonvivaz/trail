//! The scrcpy server: an external artifact, pinned by version and SHA-256, fetched once into a
//! cache directory.

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::StreamExt as _;
use sha2::{Digest as _, Sha256};
use trail_android::log::STREAM;
use trail_base::{TrailError, TrailErrorCode};
use trail_logging::LogValue;

use super::android_scrcpy_protocol::AndroidScrcpyProtocol;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidScrcpyServerDescriptor {
    pub version: String,
    pub source_url: String,
    pub sha256: String,
}

impl AndroidScrcpyServerDescriptor {
    pub fn new(version: impl Into<String>, source_url: impl Into<String>, sha256: impl Into<String>) -> Self {
        Self { version: version.into(), source_url: source_url.into(), sha256: sha256.into() }
    }

    pub fn pinned() -> Self {
        Self::new(
            AndroidScrcpyProtocol::SERVER_VERSION,
            "https://github.com/Genymobile/scrcpy/releases/download/v5.0.1/scrcpy-server-v5.0.1",
            "764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536",
        )
    }

    pub fn file_name(&self) -> String {
        format!("scrcpy-server-v{}.jar", self.version)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidScrcpyServerArtifact {
    pub file_path: PathBuf,
    pub descriptor: AndroidScrcpyServerDescriptor,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidScrcpyServerArtifactError {
    InvalidCacheDirectory,
    ExplicitArtifactMissing,
    DownloadFailed,
    DownloadExceededLimit(usize),
    ChecksumMismatch { expected: String, observed: String },
    MaterializationFailed,
}

impl std::fmt::Display for AndroidScrcpyServerArtifactError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for AndroidScrcpyServerArtifactError {}

impl From<AndroidScrcpyServerArtifactError> for TrailError {
    fn from(error: AndroidScrcpyServerArtifactError) -> Self {
        TrailError::new(TrailErrorCode::HostTransportUnavailable, error.to_string()).retryable(true)
    }
}

#[async_trait]
pub trait AndroidScrcpyServerFetching: Send + Sync {
    async fn fetch(&self, url: &str, maximum_bytes: usize) -> Result<Bytes, AndroidScrcpyServerArtifactError>;
}

/// Downloads over HTTPS, giving up as soon as the answer is larger than the limit.
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidScrcpyHttpFetcher;

#[async_trait]
impl AndroidScrcpyServerFetching for AndroidScrcpyHttpFetcher {
    async fn fetch(&self, url: &str, maximum_bytes: usize) -> Result<Bytes, AndroidScrcpyServerArtifactError> {
        use AndroidScrcpyServerArtifactError::{DownloadExceededLimit, DownloadFailed};
        if maximum_bytes == 0 {
            return Err(DownloadExceededLimit(maximum_bytes));
        }
        let failed = |error: reqwest::Error| {
            STREAM.debug("scrcpy download failed", &[("cause", LogValue::private(error))]);
            DownloadFailed
        };
        let response = reqwest::get(url).await.map_err(failed)?;
        if !response.status().is_success() {
            return Err(DownloadFailed);
        }
        if response.content_length().is_some_and(|length| length > maximum_bytes as u64) {
            return Err(DownloadExceededLimit(maximum_bytes));
        }
        let mut accumulator = AndroidScrcpyDownloadAccumulator::new(maximum_bytes);
        let mut body = response.bytes_stream();
        while let Some(chunk) = body.next().await {
            accumulator.append(&chunk.map_err(failed)?)?;
        }
        accumulator.completed_data()
    }
}

#[derive(Debug, Clone)]
pub struct AndroidScrcpyDownloadAccumulator {
    maximum_bytes: usize,
    data: Vec<u8>,
}

impl AndroidScrcpyDownloadAccumulator {
    pub fn new(maximum_bytes: usize) -> Self {
        Self { maximum_bytes, data: Vec::with_capacity(maximum_bytes.min(64 * 1_024)) }
    }

    pub fn append(&mut self, chunk: &[u8]) -> Result<(), AndroidScrcpyServerArtifactError> {
        if chunk.len() > self.maximum_bytes - self.data.len() {
            return Err(AndroidScrcpyServerArtifactError::DownloadExceededLimit(self.maximum_bytes));
        }
        self.data.extend_from_slice(chunk);
        Ok(())
    }

    pub fn completed_data(self) -> Result<Bytes, AndroidScrcpyServerArtifactError> {
        if self.data.is_empty() {
            return Err(AndroidScrcpyServerArtifactError::DownloadFailed);
        }
        Ok(self.data.into())
    }
}

/// Serializes cache admission within the process. Bytes are admitted only after SHA-256
/// verification and are published with an atomic filesystem replacement.
pub struct AndroidScrcpyServerArtifactStore {
    descriptor: AndroidScrcpyServerDescriptor,
    fetcher: Arc<dyn AndroidScrcpyServerFetching>,
    admission: tokio::sync::Mutex<()>,
}

impl Default for AndroidScrcpyServerArtifactStore {
    fn default() -> Self {
        Self::new(AndroidScrcpyServerDescriptor::pinned(), Arc::new(AndroidScrcpyHttpFetcher))
    }
}

impl AndroidScrcpyServerArtifactStore {
    pub const MAXIMUM_DOWNLOAD_BYTES: usize = 4 * 1_024 * 1_024;

    pub fn new(descriptor: AndroidScrcpyServerDescriptor, fetcher: Arc<dyn AndroidScrcpyServerFetching>) -> Self {
        Self { descriptor, fetcher, admission: tokio::sync::Mutex::new(()) }
    }

    pub async fn materialize(
        &self,
        cache_directory: &Path,
        explicit_artifact: Option<&Path>,
    ) -> Result<AndroidScrcpyServerArtifact, AndroidScrcpyServerArtifactError> {
        use AndroidScrcpyServerArtifactError as ArtifactError;
        let _admission = self.admission.lock().await;
        if let Some(explicit) = explicit_artifact {
            if std::fs::File::open(explicit).is_err() {
                return Err(ArtifactError::ExplicitArtifactMissing);
            }
            self.verify(&bounded_contents(explicit)?)?;
            return Ok(self.artifact(explicit.to_path_buf()));
        }

        if cache_directory.as_os_str().is_empty() {
            return Err(ArtifactError::InvalidCacheDirectory);
        }
        let destination = cache_directory.join(self.descriptor.file_name());
        if std::fs::File::open(&destination).is_ok() {
            match bounded_contents(&destination).and_then(|bytes| self.verify(&bytes)) {
                Ok(()) => return Ok(self.artifact(destination)),
                Err(error) => STREAM.debug(
                    "scrcpy cache rejected; fetching the pinned artifact",
                    &[("cause", LogValue::private(error))],
                ),
            }
        }

        let bytes = self.fetcher.fetch(&self.descriptor.source_url, Self::MAXIMUM_DOWNLOAD_BYTES).await?;
        if bytes.is_empty() || bytes.len() > Self::MAXIMUM_DOWNLOAD_BYTES {
            return Err(ArtifactError::DownloadExceededLimit(Self::MAXIMUM_DOWNLOAD_BYTES));
        }
        self.verify(&bytes)?;
        publish(cache_directory, &destination, &bytes).map_err(|error| {
            STREAM.debug("scrcpy cache write failed", &[("cause", LogValue::private(error))]);
            ArtifactError::MaterializationFailed
        })?;
        self.verify(&bounded_contents(&destination)?)?;
        Ok(self.artifact(destination))
    }

    fn artifact(&self, file_path: PathBuf) -> AndroidScrcpyServerArtifact {
        AndroidScrcpyServerArtifact { file_path, descriptor: self.descriptor.clone() }
    }

    fn verify(&self, bytes: &[u8]) -> Result<(), AndroidScrcpyServerArtifactError> {
        let digest: String = Sha256::digest(bytes).iter().map(|byte| format!("{byte:02x}")).collect();
        if digest == self.descriptor.sha256 {
            return Ok(());
        }
        Err(AndroidScrcpyServerArtifactError::ChecksumMismatch {
            expected: self.descriptor.sha256.clone(),
            observed: digest,
        })
    }
}

fn bounded_contents(path: &Path) -> Result<Vec<u8>, AndroidScrcpyServerArtifactError> {
    let maximum = AndroidScrcpyServerArtifactStore::MAXIMUM_DOWNLOAD_BYTES;
    let failed = |_| AndroidScrcpyServerArtifactError::MaterializationFailed;
    let count = std::fs::metadata(path).map_err(failed)?.len();
    if count == 0 || count > maximum as u64 {
        return Err(AndroidScrcpyServerArtifactError::DownloadExceededLimit(maximum));
    }
    std::fs::read(path).map_err(failed)
}

/// Writes beside the destination and renames over it, so a reader never sees half a file.
fn publish(directory: &Path, destination: &Path, bytes: &[u8]) -> std::io::Result<()> {
    std::fs::create_dir_all(directory)?;
    let mut suffix = [0_u8; 8];
    getrandom::fill(&mut suffix).map_err(|error| std::io::Error::other(error.to_string()))?;
    let staged = directory.join(format!(".scrcpy-server-{}.partial", u64::from_ne_bytes(suffix)));
    let written = std::fs::File::create_new(&staged)
        .and_then(|mut file| file.write_all(bytes).and_then(|()| file.sync_all()))
        .and_then(|()| std::fs::rename(&staged, destination));
    if written.is_err()
        && let Err(error) = std::fs::remove_file(&staged)
    {
        // It may never have been created.
        STREAM.debug("scrcpy staged file was not removed", &[("cause", LogValue::private(error))]);
    }
    written
}

