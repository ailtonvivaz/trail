//! Apple's `index2.dvtdownloadableindex` (XML or binary property list), cached on disk.
//!
//! The cache is refreshed when older than the index's own top-level `refreshInterval` (seconds;
//! 86 400 when absent). A failed refresh falls back to the stale cache.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, PoisonError};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

pub const SIMULATOR_INDEX_URL: &str =
    "https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex";
const PLATFORM_IDENTIFIER: &str = "com.apple.platform.iphoneos";
const DEFAULT_REFRESH_INTERVAL_SECONDS: f64 = 86_400.0;
/// After a failed fetch the index is not asked for again this long: detection reads it on every run,
/// and an offline Mac must not wait on the network each time.
const FETCH_RETRY_INTERVAL_SECONDS: f64 = 120.0;
const FETCH_TIMEOUT: Duration = Duration::from_secs(15);

/// When each cache file's fetch last failed.
static LAST_FAILURES: LazyLock<Mutex<HashMap<PathBuf, SystemTime>>> = LazyLock::new(Mutex::default);

/// One simulator runtime Apple publishes (`downloadables[]` of the index).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorDownloadable {
    pub build: String,
    pub version: Option<String>,
    pub file_size: i64,
    pub architectures: Vec<String>,
    /// False for a beta or release candidate (the index names them "iOS 26.4 beta 2 …").
    pub is_release: bool,
}

#[derive(Debug, thiserror::Error)]
pub enum SimulatorIndexFetchError {
    #[error("the simulator index request failed")]
    Request(#[from] reqwest::Error),
    #[error("the simulator index server answered {0}")]
    BadServerResponse(u16),
}

/// Fetches the raw index bytes; tests inject data.
#[async_trait]
pub trait SimulatorIndexFetching: Send + Sync {
    async fn fetch(&self) -> Result<Vec<u8>, SimulatorIndexFetchError>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct HttpSimulatorIndexFetcher;

#[async_trait]
impl SimulatorIndexFetching for HttpSimulatorIndexFetcher {
    async fn fetch(&self) -> Result<Vec<u8>, SimulatorIndexFetchError> {
        let client = reqwest::Client::builder().connect_timeout(FETCH_TIMEOUT).read_timeout(FETCH_TIMEOUT).build()?;
        let response = client.get(SIMULATOR_INDEX_URL).send().await?;
        if !response.status().is_success() {
            return Err(SimulatorIndexFetchError::BadServerResponse(response.status().as_u16()));
        }
        Ok(response.bytes().await?.to_vec())
    }
}

pub type WallClock = Arc<dyn Fn() -> SystemTime + Send + Sync>;

#[derive(Clone)]
pub struct SimulatorDownloadIndex {
    cache_file: PathBuf,
    fetcher: Arc<dyn SimulatorIndexFetching>,
    now: WallClock,
}

struct Parsed {
    entries: Vec<SimulatorDownloadable>,
    refresh_interval_seconds: f64,
}

struct Cached {
    parsed: Parsed,
    modified: SystemTime,
}

/// `later - earlier`, negative when the dates are the other way round.
fn seconds_since(later: SystemTime, earlier: SystemTime) -> f64 {
    match later.duration_since(earlier) {
        Ok(span) => span.as_secs_f64(),
        Err(error) => -error.duration().as_secs_f64(),
    }
}

impl SimulatorDownloadIndex {
    pub fn new(cache_file: impl Into<PathBuf>) -> Self {
        Self::with_sources(cache_file, Arc::new(HttpSimulatorIndexFetcher), Arc::new(SystemTime::now))
    }

    pub fn with_sources(
        cache_file: impl Into<PathBuf>,
        fetcher: Arc<dyn SimulatorIndexFetching>,
        now: WallClock,
    ) -> Self {
        Self { cache_file: cache_file.into(), fetcher, now }
    }

    /// The runtime for `build`, preferring an arm64 image and then the smaller one.
    pub async fn downloadable(&self, build: &str) -> Option<SimulatorDownloadable> {
        Self::pick(build, &self.entries().await)
    }

    pub fn pick(build: &str, entries: &[SimulatorDownloadable]) -> Option<SimulatorDownloadable> {
        let matching: Vec<_> = entries.iter().filter(|entry| entry.build == build).collect();
        let arm: Vec<_> = matching
            .iter()
            .copied()
            .filter(|entry| {
                entry.architectures.is_empty() || entry.architectures.iter().any(|architecture| architecture == "arm64")
            })
            .collect();
        let candidates = if arm.is_empty() { matching } else { arm };
        candidates.into_iter().min_by_key(|entry| entry.file_size).cloned()
    }

    pub async fn entries(&self) -> Vec<SimulatorDownloadable> {
        let cached = self.read_cache().await;
        let cached = match cached {
            Some(cached) if seconds_since((self.now)(), cached.modified) < cached.parsed.refresh_interval_seconds => {
                return cached.parsed.entries;
            }
            cached => cached,
        };
        let stale = || cached.map(|cached| cached.parsed.entries).unwrap_or_default();
        let failed_at = last_failures().get(&self.cache_file).copied();
        if failed_at.is_some_and(|at| seconds_since((self.now)(), at) < FETCH_RETRY_INTERVAL_SECONDS) {
            return stale();
        }
        match self.fetcher.fetch().await {
            Ok(data) => {
                let Some(parsed) = parse(&data) else {
                    LOG.debug("The simulator index could not be parsed; using the cache if any.", &[]);
                    return stale();
                };
                self.write(data).await;
                last_failures().remove(&self.cache_file);
                parsed.entries
            }
            Err(error) => {
                last_failures().insert(self.cache_file.clone(), (self.now)());
                LOG.debug("The simulator index could not be fetched", &[("error", LogValue::error(&error))]);
                stale()
            }
        }
    }

    async fn read_cache(&self) -> Option<Cached> {
        let path = self.cache_file.clone();
        let read = tokio::task::spawn_blocking(move || read_cache_file(&path)).await;
        read.unwrap_or_else(|error| {
            LOG.debug("The cached simulator index could not be read", &[("error", LogValue::error(&error))]);
            None
        })
    }

    async fn write(&self, data: Vec<u8>) {
        let path = self.cache_file.clone();
        let written = tokio::task::spawn_blocking(move || write_atomically(&path, &data)).await;
        let message = "The simulator index cache could not be written";
        match written {
            Ok(Ok(())) => {}
            Ok(Err(error)) => LOG.debug(message, &[("error", LogValue::error(&error))]),
            Err(error) => LOG.debug(message, &[("error", LogValue::error(&error))]),
        }
    }
}

fn last_failures() -> std::sync::MutexGuard<'static, HashMap<PathBuf, SystemTime>> {
    LAST_FAILURES.lock().unwrap_or_else(PoisonError::into_inner)
}

fn read_cache_file(path: &Path) -> Option<Cached> {
    let read = std::fs::metadata(path)
        .and_then(|metadata| metadata.modified())
        .and_then(|modified| std::fs::read(path).map(|data| (modified, data)));
    match read {
        Ok((modified, data)) => {
            let Some(parsed) = parse(&data) else {
                LOG.debug("The cached simulator index is unreadable; refetching.", &[]);
                return None;
            };
            Some(Cached { parsed, modified })
        }
        Err(error) => {
            if error.kind() != std::io::ErrorKind::NotFound {
                LOG.debug("The cached simulator index could not be read", &[("error", LogValue::error(&error))]);
            }
            None
        }
    }
}

fn write_atomically(path: &Path, data: &[u8]) -> std::io::Result<()> {
    if let Some(folder) = path.parent() {
        std::fs::create_dir_all(folder)?;
    }
    let temporary = path.with_extension(format!("tmp-{}", std::process::id()));
    std::fs::write(&temporary, data)?;
    std::fs::rename(&temporary, path).inspect_err(|_| {
        if let Err(error) = std::fs::remove_file(&temporary) {
            LOG.debug("A temporary index file was left behind", &[("error", LogValue::error(&error))]);
        }
    })
}

fn number(value: &plist::Value) -> Option<f64> {
    value.as_signed_integer().map(|value| value as f64).or_else(|| value.as_real())
}

fn parse(data: &[u8]) -> Option<Parsed> {
    let object = match plist::from_bytes::<plist::Value>(data) {
        Ok(object) => object,
        Err(error) => {
            LOG.debug("The simulator index is not a property list", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    let root = object.as_dictionary()?;
    let downloadables: Vec<_> =
        root.get("downloadables")?.as_array()?.iter().map(plist::Value::as_dictionary).collect::<Option<_>>()?;
    let interval = root.get("refreshInterval").and_then(number).unwrap_or(DEFAULT_REFRESH_INTERVAL_SECONDS);
    let entries = downloadables.into_iter().filter_map(entry).collect();
    Some(Parsed {
        entries,
        refresh_interval_seconds: if interval > 0.0 { interval } else { DEFAULT_REFRESH_INTERVAL_SECONDS },
    })
}

fn entry(item: &plist::Dictionary) -> Option<SimulatorDownloadable> {
    let text = |dictionary: &plist::Dictionary, key: &str| {
        dictionary.get(key).and_then(plist::Value::as_string).map(str::to_owned)
    };
    if text(item, "platform").as_deref() != Some(PLATFORM_IDENTIFIER) {
        return None;
    }
    let simulator = item.get("simulatorVersion")?.as_dictionary()?;
    let file_size = item.get("fileSize")?;
    let file_size = file_size.as_signed_integer().or_else(|| file_size.as_real().map(|value| value as i64))?;
    let architectures = item
        .get("architectures")
        .and_then(plist::Value::as_array)
        .and_then(|values| values.iter().map(|value| value.as_string().map(str::to_owned)).collect());
    Some(SimulatorDownloadable {
        build: text(simulator, "buildUpdate")?,
        version: text(simulator, "version"),
        file_size,
        architectures: architectures.unwrap_or_default(),
        is_release: is_release_name(text(item, "name").as_deref()),
    })
}

/// The index names pre-releases "iOS 27.3 beta 2 Simulator Runtime" and "iOS 26.5 Release Candidate
/// Simulator Runtime"; a missing name counts as a release.
fn is_release_name(name: Option<&str>) -> bool {
    let Some(name) = name.map(str::to_lowercase) else { return true };
    !name.contains("beta") && !name.contains("release candidate")
}
