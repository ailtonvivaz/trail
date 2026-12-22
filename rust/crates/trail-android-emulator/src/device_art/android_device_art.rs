//! Android Studio's device art, downloaded on demand and kept only when every file matches.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use trail_android::log::DEVICE_FRAME as LOG;
use trail_android_runner::AndroidRunnerArtifactDigest;
use trail_base::{Buffering, ContinuousRuntimeClock, EventSender, EventStream, SharedClock, event_stream};
use trail_logging::LogValue;

use super::android_device_art_manifest_pinned::{COMMIT, DEVICES};
use crate::files::{is_directory, write_atomically};

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole, so a panic elsewhere cannot corrupt it.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// One file of a device's art.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidDeviceArtManifestFile {
    /// Relative to the device folder (`layout`, `closed/back.webp`).
    pub path: String,
    pub byte_count: usize,
    pub sha256: String,
}

impl AndroidDeviceArtManifestFile {
    pub fn new(path: impl Into<String>, byte_count: usize, sha256: impl Into<String>) -> Self {
        Self { path: path.into(), byte_count, sha256: sha256.into() }
    }
}

/// Android Studio's device art, pinned to one AOSP commit: every file of every device with its
/// size and SHA-256.
///
/// Trail never ships the art. When an AVD's hardware profile has no skin on this host, Trail
/// downloads that one device's files from AOSP and keeps them in its data folder; a file whose
/// size or hash differs from the manifest is refused, and nothing partial is ever kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidDeviceArtManifest {
    pub commit: String,
    pub devices: HashMap<String, Vec<AndroidDeviceArtManifestFile>>,
}

static PINNED: LazyLock<AndroidDeviceArtManifest> = LazyLock::new(|| AndroidDeviceArtManifest {
    commit: COMMIT.to_owned(),
    devices: DEVICES
        .iter()
        .map(|(model, files)| {
            let files = files
                .iter()
                .map(|(path, byte_count, sha256)| AndroidDeviceArtManifestFile::new(*path, *byte_count, *sha256))
                .collect();
            ((*model).to_owned(), files)
        })
        .collect(),
});

impl AndroidDeviceArtManifest {
    pub const REPOSITORY_BASE: &'static str = "https://android.googlesource.com/platform/tools/adt/idea/+";
    pub const ART_PATH: &'static str = "artwork/resources/device-art-resources";
    /// Layout paths the resolver reads, sorted: a flat skin at the root, a foldable one per
    /// posture.
    pub const LAYOUT_PATHS: [&'static str; 3] = ["closed/layout", "default/layout", "layout"];

    pub fn new(commit: impl Into<String>, devices: HashMap<String, Vec<AndroidDeviceArtManifestFile>>) -> Self {
        Self { commit: commit.into(), devices }
    }

    /// The art at the commit Trail pins.
    pub fn pinned() -> &'static Self {
        &PINNED
    }

    /// The device's files when they make an Emulator skin. AOSP also keeps art without a `layout`
    /// (generic `phone`, `watch_round`, `ai_glasses_device`…): nothing Trail can draw, so it is
    /// never downloaded nor offered as a repair.
    pub fn skin_files(&self, model: &str) -> Option<&[AndroidDeviceArtManifestFile]> {
        let files = self.devices.get(model)?;
        files.iter().any(|file| Self::LAYOUT_PATHS.contains(&file.path.as_str())).then_some(files.as_slice())
    }

    /// The device's folder at the pinned commit, as a person opens it in a browser.
    pub fn folder_url(&self, model: &str) -> Option<String> {
        self.skin_files(model)?;
        valid_url(format!("{}/{}/{}/{model}/", Self::REPOSITORY_BASE, self.commit, Self::ART_PATH))
    }

    /// One file's bytes at the pinned commit: Gitiles serves them base64 (`?format=TEXT`).
    pub fn file_url(&self, model: &str, path: &str) -> Option<String> {
        valid_url(format!("{}/{}/{}/{model}/{path}?format=TEXT", Self::REPOSITORY_BASE, self.commit, Self::ART_PATH))
    }
}

fn valid_url(text: String) -> Option<String> {
    reqwest::Url::parse(&text).ok().map(String::from)
}

/// Why a device's art could not be fetched or kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidDeviceArtError {
    HttpStatus(u16),
    MalformedBody,
    SizeMismatch {
        path: String,
    },
    HashMismatch {
        path: String,
    },
    UnsafePath(String),
    /// The request did not complete (no network, a timeout, TLS).
    Transport(String),
}

impl std::fmt::Display for AndroidDeviceArtError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::HttpStatus(status) => write!(formatter, "HTTP status {status}"),
            Self::MalformedBody => formatter.write_str("malformed body"),
            Self::SizeMismatch { path } => write!(formatter, "size mismatch: {path}"),
            Self::HashMismatch { path } => write!(formatter, "hash mismatch: {path}"),
            Self::UnsafePath(path) => write!(formatter, "unsafe path: {path}"),
            Self::Transport(cause) => write!(formatter, "transport: {cause}"),
        }
    }
}

impl std::error::Error for AndroidDeviceArtError {}

/// Fetches one manifest file's raw bytes.
#[async_trait]
pub trait AndroidDeviceArtFetching: Send + Sync {
    async fn fetch(&self, url: &str) -> Result<Vec<u8>, AndroidDeviceArtError>;
}

/// Gitiles over HTTPS: `?format=TEXT` answers the file base64-encoded. A request idle for 15
/// seconds times out. The HTTP client is made on the first fetch.
#[derive(Default)]
pub struct GitilesDeviceArtFetcher {
    client: std::sync::OnceLock<Result<reqwest::Client, String>>,
}

#[async_trait]
impl AndroidDeviceArtFetching for GitilesDeviceArtFetcher {
    async fn fetch(&self, url: &str) -> Result<Vec<u8>, AndroidDeviceArtError> {
        let client = self.client.get_or_init(|| {
            reqwest::Client::builder()
                .user_agent("Trail")
                .connect_timeout(Duration::from_secs(15))
                .read_timeout(Duration::from_secs(15))
                .build()
                .map_err(|error| error.to_string())
        });
        let client = client.as_ref().map_err(|cause| AndroidDeviceArtError::Transport(cause.clone()))?;
        let transport = |error: reqwest::Error| AndroidDeviceArtError::Transport(error.to_string());
        let response = client.get(url).send().await.map_err(transport)?;
        if response.status() != reqwest::StatusCode::OK {
            return Err(AndroidDeviceArtError::HttpStatus(response.status().as_u16()));
        }
        let body = response.bytes().await.map_err(transport)?;
        let text: String =
            String::from_utf8_lossy(&body).chars().filter(|character| !character.is_whitespace()).collect();
        STANDARD.decode(text).map_err(|_| AndroidDeviceArtError::MalformedBody)
    }
}

/// Why a download did not land: a refused or failed fetch, or the host's disk.
#[derive(Debug)]
enum DownloadError {
    Art(AndroidDeviceArtError),
    Io(std::io::Error),
}

impl std::fmt::Display for DownloadError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Art(error) => std::fmt::Display::fmt(error, formatter),
            Self::Io(error) => std::fmt::Display::fmt(error, formatter),
        }
    }
}

impl std::error::Error for DownloadError {}

impl From<AndroidDeviceArtError> for DownloadError {
    fn from(error: AndroidDeviceArtError) -> Self {
        Self::Art(error)
    }
}

impl From<std::io::Error> for DownloadError {
    fn from(error: std::io::Error) -> Self {
        Self::Io(error)
    }
}

type PendingDownload = Shared<BoxFuture<'static, Option<PathBuf>>>;

#[derive(Default)]
struct State {
    pending: HashMap<String, PendingDownload>,
    failed_at: HashMap<String, u64>,
}

/// The downloaded art, one folder per device under `<data>/device-art/<commit>/`, each laid out
/// like `<sdk>/skins/<device>` so the resolver reads it as a skin.
///
/// A device folder exists only complete: files land in a temporary sibling that is renamed into
/// place after every file matched the manifest. Concurrent requests for one device share one
/// download; a failed download is not retried for `retry_delay`, so a device without network does
/// not ask AOSP again at every frame request.
pub struct AndroidDeviceArtStore {
    this: Weak<Self>,
    manifest: Arc<AndroidDeviceArtManifest>,
    root: PathBuf,
    fetcher: Arc<dyn AndroidDeviceArtFetching>,
    retry_delay: Duration,
    clock: SharedClock,
    state: Mutex<State>,
    landed: AndroidDeviceArtSignal,
}

impl AndroidDeviceArtStore {
    /// How long a failed download holds further tries off.
    pub const RETRY_DELAY: Duration = Duration::from_secs(300);

    /// The pinned manifest over Gitiles, with a five-minute hold after a failed download.
    pub fn new(data_directory: &Path) -> Arc<Self> {
        Self::with(
            data_directory,
            AndroidDeviceArtManifest::pinned().clone(),
            Arc::new(GitilesDeviceArtFetcher::default()),
            Self::RETRY_DELAY,
            ContinuousRuntimeClock::shared(),
        )
    }

    pub fn with(
        data_directory: &Path,
        manifest: AndroidDeviceArtManifest,
        fetcher: Arc<dyn AndroidDeviceArtFetching>,
        retry_delay: Duration,
        clock: SharedClock,
    ) -> Arc<Self> {
        let root = crate::files::standardized(&data_directory.join("device-art").join(&manifest.commit));
        Arc::new_cyclic(|this| Self {
            this: this.clone(),
            manifest: Arc::new(manifest),
            root,
            fetcher,
            retry_delay,
            clock,
            state: Mutex::default(),
            landed: AndroidDeviceArtSignal::default(),
        })
    }

    pub fn manifest(&self) -> &AndroidDeviceArtManifest {
        &self.manifest
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    /// Where the device's art lives once downloaded, whether or not it is there yet.
    pub fn directory(&self, model: &str) -> PathBuf {
        self.root.join(model)
    }

    /// The device's art folder when it is already downloaded. No network.
    pub fn downloaded_directory(&self, model: &str) -> Option<PathBuf> {
        self.manifest.skin_files(model)?;
        let directory = self.directory(model);
        is_directory(&directory).then_some(directory)
    }

    /// The devices whose art is downloaded now, sorted. No network.
    pub fn downloaded_models(&self) -> Vec<String> {
        let names = std::fs::read_dir(&self.root).and_then(|entries| {
            entries
                .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
                .collect::<std::io::Result<Vec<String>>>()
        });
        let names = match names {
            Ok(names) => names,
            Err(error) => {
                // Usual before the first download: the folder does not exist yet.
                LOG.debug("No downloaded device art folder", &[("error", LogValue::error(&error))]);
                return Vec::new();
            }
        };
        let mut models: Vec<String> =
            names.into_iter().filter(|name| self.downloaded_directory(name).is_some()).collect();
        models.sort();
        models
    }

    /// Yields after each download that lands (`downloaded_models` then has it).
    pub fn changes(&self) -> EventStream<()> {
        self.landed.changes()
    }

    /// Starts the device's download when it is known, not downloaded and not held off by a recent
    /// failure, without waiting for it: a frame request answers at once, and `changes` tells when
    /// the art is there.
    pub fn prefetch(&self, model: &str) {
        if self.manifest.skin_files(model).is_none() || self.downloaded_directory(model).is_some() {
            return;
        }
        let Some(this) = self.this.upgrade() else { return };
        let model = model.to_owned();
        tokio::spawn(async move {
            this.ensure(&model, false).await;
        });
    }

    /// The device's art folder, downloading it first when needed. `None` when the manifest does
    /// not know the device or the download failed (logged). A failure holds further tries off for
    /// `retry_delay`, so a mirror offline does not hammer AOSP; `ignoring_recent_failure` (an
    /// explicit repair the person asked for) tries again at once.
    pub async fn ensure(&self, model: &str, ignoring_recent_failure: bool) -> Option<PathBuf> {
        let files = self.manifest.skin_files(model)?.to_vec();
        if let Some(downloaded) = self.downloaded_directory(model) {
            return Some(downloaded);
        }
        let download = {
            let mut state = locked(&self.state);
            if let Some(pending) = state.pending.get(model) {
                pending.clone()
            } else {
                let retry_delay = u64::try_from(self.retry_delay.as_nanos()).unwrap_or(u64::MAX);
                if !ignoring_recent_failure
                    && let Some(failed) = state.failed_at.get(model)
                    && self.clock.now() < failed.saturating_add(retry_delay)
                {
                    drop(state);
                    LOG.debug(
                        "Device art download skipped after a recent failure",
                        &[("model", LogValue::private(model))],
                    );
                    return None;
                }
                let this = self.this.upgrade()?;
                let key = model.to_owned();
                let model = model.to_owned();
                // The download runs to its end in its own task, also when every caller is gone,
                // and records its outcome itself.
                let download = tokio::spawn({
                    let (manifest, fetcher, root) = (self.manifest.clone(), self.fetcher.clone(), self.root.clone());
                    async move {
                        let result = Self::download(&model, &files, &manifest, fetcher.as_ref(), &root).await;
                        this.finish(&model, result.is_some());
                        result
                    }
                })
                .map(|joined| {
                    joined.unwrap_or_else(|error| {
                        LOG.debug("Device art download task failed", &[("cause", LogValue::private(error))]);
                        None
                    })
                })
                .boxed()
                .shared();
                state.pending.insert(key, download.clone());
                download
            }
        };
        download.await
    }

    fn finish(&self, model: &str, landed: bool) {
        {
            let mut state = locked(&self.state);
            state.pending.remove(model);
            if landed {
                state.failed_at.remove(model);
            } else {
                state.failed_at.insert(model.to_owned(), self.clock.now());
            }
        }
        if landed {
            self.landed.notify();
        }
    }

    async fn download(
        model: &str,
        files: &[AndroidDeviceArtManifestFile],
        manifest: &AndroidDeviceArtManifest,
        fetcher: &dyn AndroidDeviceArtFetching,
        root: &Path,
    ) -> Option<PathBuf> {
        let destination = root.join(model);
        let staging = root.join(format!(".download-{model}-{}", uuid::Uuid::new_v4().to_string().to_uppercase()));
        let downloaded: Result<(), DownloadError> = async {
            for file in files {
                if file.path.starts_with('/') || file.path.split('/').any(|component| component == "..") {
                    return Err(AndroidDeviceArtError::UnsafePath(file.path.clone()).into());
                }
                let Some(url) = manifest.file_url(model, &file.path) else {
                    return Err(AndroidDeviceArtError::UnsafePath(file.path.clone()).into());
                };
                let data = fetcher.fetch(&url).await?;
                if data.len() != file.byte_count {
                    return Err(AndroidDeviceArtError::SizeMismatch { path: file.path.clone() }.into());
                }
                if AndroidRunnerArtifactDigest::hex_digest(&data) != file.sha256 {
                    return Err(AndroidDeviceArtError::HashMismatch { path: file.path.clone() }.into());
                }
                let target = staging.join(&file.path);
                if let Some(parent) = target.parent() {
                    std::fs::create_dir_all(parent)?;
                }
                write_atomically(&target, &data)?;
            }
            Ok(())
        }
        .await;
        let placed = downloaded.and_then(|()| match move_item(&staging, &destination) {
            Ok(()) => Ok(()),
            Err(error) => {
                // Another Trail on this host finished the same device first: its copy is complete.
                if !destination.exists() {
                    return Err(error.into());
                }
                LOG.debug(
                    "Device art already placed by another download",
                    &[("model", LogValue::private(model)), ("error", LogValue::error(&error))],
                );
                Self::remove_staging(&staging);
                Ok(())
            }
        });
        match placed {
            Ok(()) => {
                LOG.notice(
                    "Downloaded device art",
                    &[
                        ("model", LogValue::private(model)),
                        ("files", LogValue::public(files.len())),
                        ("commit", LogValue::private(&manifest.commit)),
                    ],
                );
                Some(destination)
            }
            Err(error) => {
                LOG.notice(
                    "Device art download failed",
                    &[("model", LogValue::private(model)), ("error", LogValue::error(&error))],
                );
                Self::remove_staging(&staging);
                None
            }
        }
    }

    fn remove_staging(staging: &Path) {
        if !staging.exists() {
            return;
        }
        if let Err(error) = std::fs::remove_dir_all(staging) {
            LOG.debug("Device art staging folder not removed", &[("error", LogValue::error(&error))]);
        }
    }
}

/// Moves `source` to `destination`, refusing an existing destination: a rename never replaces a
/// folder another download already placed.
fn move_item(source: &Path, destination: &Path) -> std::io::Result<()> {
    if destination.exists() {
        return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "the destination already exists"));
    }
    std::fs::rename(source, destination)
}

/// "A download landed", to every observer at once; each stream keeps at most one pending wake-up.
#[derive(Default)]
pub struct AndroidDeviceArtSignal {
    state: Arc<Mutex<SignalState>>,
}

#[derive(Default)]
struct SignalState {
    next_id: u64,
    observers: HashMap<u64, EventSender<()>>,
}

impl AndroidDeviceArtSignal {
    pub fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            let mut state = locked(&self.state);
            state.next_id += 1;
            let id = state.next_id;
            state.observers.insert(id, sender.clone());
            id
        };
        let state = Arc::downgrade(&self.state);
        sender.on_termination(move |_| {
            if let Some(state) = state.upgrade() {
                locked(&state).observers.remove(&id);
            }
        });
        stream
    }

    pub fn notify(&self) {
        let observers: Vec<EventSender<()>> = locked(&self.state).observers.values().cloned().collect();
        for observer in observers {
            observer.send(());
        }
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use trail_base::testing::FakeRuntimeClock;

    use super::*;
    use crate::test_support::StaticArtFetcher;

    const BACK: &[u8] = b"back-bytes";
    const LAYOUT: &[u8] = b"parts {}";

    fn manifest() -> AndroidDeviceArtManifest {
        AndroidDeviceArtManifest::new(
            "abc123",
            HashMap::from([(
                "pixel_fold".to_owned(),
                vec![
                    AndroidDeviceArtManifestFile::new(
                        "closed/layout",
                        LAYOUT.len(),
                        AndroidRunnerArtifactDigest::hex_digest(LAYOUT),
                    ),
                    AndroidDeviceArtManifestFile::new(
                        "closed/back.webp",
                        BACK.len(),
                        AndroidRunnerArtifactDigest::hex_digest(BACK),
                    ),
                ],
            )]),
        )
    }

    fn store(data: &Path, fetcher: Arc<StaticArtFetcher>) -> Arc<AndroidDeviceArtStore> {
        AndroidDeviceArtStore::with(
            data,
            manifest(),
            fetcher,
            Duration::from_secs(300),
            Arc::new(FakeRuntimeClock::new(1_000_000_000)),
        )
    }

    fn files(back: &[u8]) -> HashMap<String, Vec<u8>> {
        HashMap::from([("closed/layout".to_owned(), LAYOUT.to_vec()), ("closed/back.webp".to_owned(), back.to_vec())])
    }

    /// Downloads one device's files at the pinned commit into Trail's data folder, once.
    #[tokio::test]
    async fn downloads_once() {
        let data = tempfile::tempdir().unwrap();
        let fetcher = Arc::new(StaticArtFetcher::new(files(BACK)));
        let store = store(data.path(), fetcher.clone());

        assert_eq!(store.downloaded_directory("pixel_fold"), None);
        let (first, second) = tokio::join!(store.ensure("pixel_fold", false), store.ensure("pixel_fold", false));
        let directory = first.expect("the download lands");
        assert_eq!(second.as_ref(), Some(&directory));
        assert!(directory.ends_with("device-art/abc123/pixel_fold"));
        assert_eq!(std::fs::read(directory.join("closed/back.webp")).unwrap(), BACK);
        let requested = fetcher.requested();
        assert_eq!(requested.len(), 2);
        assert!(requested.iter().all(|url| {
            url.contains("/+/abc123/artwork/resources/device-art-resources/pixel_fold/")
                && url.ends_with("?format=TEXT")
        }));

        assert_eq!(store.ensure("pixel_fold", false).await, Some(directory));
        assert_eq!(fetcher.requested().len(), 2);
    }

    /// A file whose hash differs is refused: nothing kept, and no retry until the delay passes.
    #[tokio::test]
    async fn refuses_mismatch() {
        let data = tempfile::tempdir().unwrap();
        let fetcher = Arc::new(StaticArtFetcher::new(files(b"tampered!!")));
        let store = store(data.path(), fetcher.clone());

        assert_eq!(store.ensure("pixel_fold", false).await, None);
        assert_eq!(store.downloaded_directory("pixel_fold"), None);
        let leftovers = std::fs::read_dir(store.root()).unwrap().count();
        assert_eq!(leftovers, 0);
        let attempts = fetcher.requested().len();
        assert_eq!(store.ensure("pixel_fold", false).await, None);
        assert_eq!(fetcher.requested().len(), attempts);
        // An explicit repair tries again at once.
        assert_eq!(store.ensure("pixel_fold", true).await, None);
        assert!(fetcher.requested().len() > attempts);
    }

    /// A device the manifest does not know never reaches the network.
    #[tokio::test]
    async fn unknown_device() {
        let data = tempfile::tempdir().unwrap();
        let fetcher = Arc::new(StaticArtFetcher::new(HashMap::new()));
        let store = store(data.path(), fetcher.clone());
        assert_eq!(store.ensure("galaxy_s99", false).await, None);
        assert!(fetcher.requested().is_empty());
    }

    /// The pinned manifest covers the Pixel phones and foldables Trail meets.
    #[test]
    fn pinned_manifest() {
        let pinned = AndroidDeviceArtManifest::pinned();
        assert_eq!(pinned.commit.len(), 40);
        for model in ["pixel_8", "pixel_fold", "pixel_9_pro_fold"] {
            let files = pinned.devices.get(model).expect("the pinned manifest has the device");
            assert!(files.iter().all(|file| file.sha256.len() == 64 && file.byte_count > 0));
        }
        assert!(pinned.devices["pixel_fold"].iter().any(|file| file.path == "closed/layout"));
    }
}
