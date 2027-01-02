//! Google's SDK repository XMLs: their packages and license texts, and the cached copies of them.

use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use quick_xml::XmlVersion;
use quick_xml::events::{BytesStart, Event};
use reqwest::Url;
use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use trail_logging::{Area, LogValue, Logger};

use crate::downloader::AndroidPackageDownloadError;
use crate::files;

static LOG: Logger = Logger::new(Area::Android, "device");

/// A package revision as Google's repository XML spells it (`<major>/<minor>/<micro>/<preview>`).
/// A stable release (no `preview`) is newer than any preview of the same number.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct AndroidRepositoryRevision {
    pub major: u64,
    pub minor: u64,
    pub micro: u64,
    pub preview: Option<u64>,
}

impl AndroidRepositoryRevision {
    pub const fn new(major: u64, minor: u64, micro: u64) -> Self {
        Self { major, minor, micro, preview: None }
    }

    /// `35.4.9`, `36.1.9-rc1`: the first three numbers (a preview marker is dropped). `None`
    /// without digits.
    pub fn parse(text: &str) -> Option<Self> {
        let mut numbers = text
            .split(|c: char| !c.is_numeric())
            .filter(|part| !part.is_empty())
            .take(3)
            .filter_map(|part| part.parse::<u64>().ok());
        let major = numbers.next()?;
        Some(Self::new(major, numbers.next().unwrap_or(0), numbers.next().unwrap_or(0)))
    }
}

impl Ord for AndroidRepositoryRevision {
    fn cmp(&self, other: &Self) -> Ordering {
        (self.major, self.minor, self.micro).cmp(&(other.major, other.minor, other.micro)).then_with(|| {
            match (self.preview, other.preview) {
                (None, None) => Ordering::Equal,
                (None, Some(_)) => Ordering::Greater,
                (Some(_), None) => Ordering::Less,
                (Some(left), Some(right)) => left.cmp(&right),
            }
        })
    }
}

impl PartialOrd for AndroidRepositoryRevision {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl std::fmt::Display for AndroidRepositoryRevision {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}.{}.{}", self.major, self.minor, self.micro)?;
        match self.preview {
            Some(preview) => write!(f, "-rc{preview}"),
            None => Ok(()),
        }
    }
}

/// One downloadable `<archive>` of a package.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRepositoryArchive {
    /// Absolute: resolved against the manifest's base URL.
    pub url: Url,
    pub size_bytes: i64,
    pub sha1: String,
    /// `macosx`, `linux`, `windows`; `None` when the archive is for every host.
    pub host_os: Option<String>,
    /// `aarch64`, `x64`; `None` when the archive is for every architecture.
    pub host_arch: Option<String>,
}

impl AndroidRepositoryArchive {
    pub fn matches(&self, os: &str, arch: &str) -> bool {
        self.host_os.as_deref().is_none_or(|own| own == os) && self.host_arch.as_deref().is_none_or(|own| own == arch)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRepositoryDependency {
    pub path: String,
    pub min_revision: Option<AndroidRepositoryRevision>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRepositoryPackage {
    pub path: String,
    pub revision: AndroidRepositoryRevision,
    /// `channel-0` is stable.
    pub channel: String,
    pub license_id: Option<String>,
    pub dependencies: Vec<AndroidRepositoryDependency>,
    pub archives: Vec<AndroidRepositoryArchive>,
}

impl AndroidRepositoryPackage {
    /// The archive for this host: the first whose host OS and architecture match or are absent.
    pub fn archive(&self, os: &str, arch: &str) -> Option<&AndroidRepositoryArchive> {
        self.archives.iter().find(|archive| archive.matches(os, arch))
    }
}

/// The machine packages are installed for, spelled as the repository spells it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AndroidRepositoryHost {
    pub os: &'static str,
    pub arch: &'static str,
}

impl AndroidRepositoryHost {
    pub const APPLE_SILICON: Self = Self { os: "macosx", arch: "aarch64" };

    pub const fn new(os: &'static str, arch: &'static str) -> Self {
        Self { os, arch }
    }

    /// The host this process runs on. A combination Google publishes no archive for simply finds
    /// no package.
    pub fn current() -> Self {
        let os = match std::env::consts::OS {
            "macos" => "macosx",
            other => other,
        };
        let arch = match std::env::consts::ARCH {
            "x86_64" => "x64",
            other => other,
        };
        Self { os, arch }
    }

    /// The ABI of the system images that run accelerated on this machine.
    pub fn image_abi(self) -> &'static str {
        if self.arch == "aarch64" { "arm64-v8a" } else { "x86_64" }
    }

    /// The file name of an SDK executable on this host.
    pub fn executable(self, name: &str) -> String {
        if self.os == "windows" { format!("{name}.exe") } else { name.to_owned() }
    }

    pub fn is_macos(self) -> bool {
        self.os == "macosx"
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AndroidRepositoryManifestError {
    #[error("malformed repository XML: {0}")]
    MalformedXml(String),
    #[error("no cached copy of {0}")]
    NoCachedManifest(String),
    /// The request failed and there is no copy to fall back on.
    #[error(transparent)]
    Fetch(AndroidPackageDownloadError),
}

/// The packages and license texts of one or more repository XMLs (`repository2-3.xml`,
/// `sys-img/google_apis/sys-img2-3.xml`). Pure data: parsing never touches the network.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AndroidRepositoryManifest {
    pub packages: Vec<AndroidRepositoryPackage>,
    /// License text by `<license id>`.
    pub licenses: BTreeMap<String, String>,
}

impl AndroidRepositoryManifest {
    pub const REPOSITORY_BASE_URL: &'static str = "https://dl.google.com/android/repository/";
    pub const GOOGLE_APIS_SYSTEM_IMAGES_BASE_URL: &'static str =
        "https://dl.google.com/android/repository/sys-img/google_apis/";
    pub const STABLE_CHANNEL: &'static str = "channel-0";

    pub fn parse(data: &[u8], base_url: &str) -> Result<Self, AndroidRepositoryManifestError> {
        let base = Url::parse(base_url)
            .map_err(|error| AndroidRepositoryManifestError::MalformedXml(format!("base URL: {error}")))?;
        let mut builder = Builder::new(base);
        builder.read(data).map_err(|(position, reason)| {
            LOG.debug(
                "Android repository manifest rejected",
                &[("position", LogValue::public(position)), ("reason", LogValue::private(&reason))],
            );
            AndroidRepositoryManifestError::MalformedXml(reason)
        })?;
        Ok(Self { packages: builder.packages, licenses: builder.licenses })
    }

    /// This manifest plus another (the sets are disjoint in practice; the other's license wins on
    /// a clash).
    #[must_use]
    pub fn merging(mut self, other: Self) -> Self {
        self.packages.extend(other.packages);
        self.licenses.extend(other.licenses);
        self
    }

    /// The newest stable (`channel-0`) release of `path` that has an archive for `host`.
    pub fn latest(&self, path: &str, host: AndroidRepositoryHost) -> Option<&AndroidRepositoryPackage> {
        self.packages
            .iter()
            .filter(|package| {
                package.path == path
                    && package.channel == Self::STABLE_CHANNEL
                    && package.archive(host.os, host.arch).is_some()
            })
            .max_by_key(|package| package.revision)
    }

    pub fn license_text(&self, package: &AndroidRepositoryPackage) -> Option<&str> {
        package.license_id.as_ref().and_then(|id| self.licenses.get(id)).map(String::as_str)
    }
}

struct PackageDraft {
    path: String,
    revision: AndroidRepositoryRevision,
    channel: String,
    license_id: Option<String>,
    dependencies: Vec<AndroidRepositoryDependency>,
    archives: Vec<AndroidRepositoryArchive>,
}

#[derive(Default)]
struct ArchiveDraft {
    url: Option<String>,
    size: Option<i64>,
    sha1: Option<String>,
    host_os: Option<String>,
    host_arch: Option<String>,
}

struct Builder {
    packages: Vec<AndroidRepositoryPackage>,
    licenses: BTreeMap<String, String>,
    base: Url,
    stack: Vec<String>,
    text: String,
    license_id: Option<String>,
    package: Option<PackageDraft>,
    dependency: Option<AndroidRepositoryDependency>,
    archive: Option<ArchiveDraft>,
    checksum_type: Option<String>,
}

type ReadError = (u64, String);

fn local_name(name: &[u8]) -> String {
    let name = String::from_utf8_lossy(name);
    name.rsplit(':').next().unwrap_or_default().to_owned()
}

fn attribute(start: &BytesStart<'_>, name: &str) -> Result<Option<String>, String> {
    for attribute in start.attributes() {
        let attribute = attribute.map_err(|error| error.to_string())?;
        if attribute.key.as_ref() == name.as_bytes() {
            let value = attribute.normalized_value(XmlVersion::Implicit1_0).map_err(|error| error.to_string())?;
            return Ok(Some(value.into_owned()));
        }
    }
    Ok(None)
}

impl Builder {
    fn new(base: Url) -> Self {
        Self {
            packages: Vec::new(),
            licenses: BTreeMap::new(),
            base,
            stack: Vec::new(),
            text: String::new(),
            license_id: None,
            package: None,
            dependency: None,
            archive: None,
            checksum_type: None,
        }
    }

    fn read(&mut self, data: &[u8]) -> Result<(), ReadError> {
        let mut reader = quick_xml::Reader::from_reader(data);
        let mut buffer = Vec::new();
        let mut saw_element = false;
        loop {
            let event = reader.read_event_into(&mut buffer);
            let position = reader.buffer_position();
            let fail = |reason: String| (position, reason);
            match event.map_err(|error| fail(error.to_string()))? {
                Event::Start(start) => {
                    saw_element = true;
                    self.start(&start).map_err(fail)?;
                }
                Event::Empty(start) => {
                    saw_element = true;
                    self.start(&start).map_err(fail)?;
                    self.end();
                }
                Event::End(_) => self.end(),
                // Line ends are normalized as an XML parser does, so a license reads the same
                // whatever the server sends.
                Event::Text(content) => self.append(&content),
                Event::CData(content) => self.append(&content),
                Event::GeneralRef(reference) => {
                    let entity = String::from_utf8_lossy(&reference).into_owned();
                    if let Ok(Some(character)) = reference.resolve_char_ref() {
                        self.text.push(character);
                    } else if let Some(value) = quick_xml::escape::resolve_predefined_entity(&entity) {
                        self.text.push_str(value);
                    } else {
                        // Entities a document declares itself, external ones included, are never
                        // resolved.
                        LOG.debug("Android repository entity ignored", &[]);
                    }
                }
                Event::Eof => break,
                _ => {}
            }
            buffer.clear();
        }
        if !saw_element || !self.stack.is_empty() {
            return Err((reader.buffer_position(), "the document ends early".to_owned()));
        }
        Ok(())
    }

    fn append(&mut self, content: &[u8]) {
        let content = String::from_utf8_lossy(content);
        self.text.push_str(&content.replace("\r\n", "\n").replace('\r', "\n"));
    }

    fn start(&mut self, start: &BytesStart<'_>) -> Result<(), String> {
        let name = local_name(start.name().as_ref());
        self.text.clear();
        match name.as_str() {
            "license" if self.package.is_none() => self.license_id = attribute(start, "id")?,
            "remotePackage" => {
                self.package = Some(PackageDraft {
                    path: attribute(start, "path")?.unwrap_or_default(),
                    revision: AndroidRepositoryRevision::default(),
                    channel: String::new(),
                    license_id: None,
                    dependencies: Vec::new(),
                    archives: Vec::new(),
                });
            }
            "uses-license" => {
                if let Some(package) = &mut self.package {
                    package.license_id = attribute(start, "ref")?;
                }
            }
            "channelRef" => {
                if let Some(package) = &mut self.package {
                    package.channel = attribute(start, "ref")?.unwrap_or_default();
                }
            }
            "dependency" => {
                let path = attribute(start, "path")?.unwrap_or_default();
                self.dependency = Some(AndroidRepositoryDependency { path, min_revision: None });
            }
            "min-revision" => {
                if let Some(dependency) = &mut self.dependency {
                    dependency.min_revision = Some(AndroidRepositoryRevision::default());
                }
            }
            "archive" => self.archive = Some(ArchiveDraft::default()),
            "checksum" => self.checksum_type = attribute(start, "type")?,
            _ => {}
        }
        self.stack.push(name);
        Ok(())
    }

    fn end(&mut self) {
        let Some(name) = self.stack.pop() else { return };
        let value = std::mem::take(&mut self.text).trim().to_owned();
        match name.as_str() {
            "license" if self.package.is_none() => {
                if let Some(id) = self.license_id.take() {
                    self.licenses.insert(id, value);
                }
            }
            "major" | "minor" | "micro" | "preview" => self.apply_revision_component(&name, &value),
            "size" => {
                if let Some(archive) = &mut self.archive {
                    archive.size = value.parse().ok();
                }
            }
            "checksum" => {
                let is_sha1 = self.checksum_type.as_deref().is_none_or(|kind| kind == "sha1");
                if let Some(archive) = &mut self.archive
                    && archive.sha1.is_none()
                    && !value.is_empty()
                    && is_sha1
                {
                    archive.sha1 = Some(value.to_lowercase());
                }
            }
            "url" => {
                if let Some(archive) = &mut self.archive {
                    archive.url = Some(value);
                }
            }
            "host-os" => {
                if let Some(archive) = &mut self.archive {
                    archive.host_os = Some(value);
                }
            }
            "host-arch" => {
                if let Some(archive) = &mut self.archive {
                    archive.host_arch = Some(value);
                }
            }
            "archive" => self.finish_archive(),
            "dependency" => {
                if let (Some(dependency), Some(package)) = (self.dependency.take(), &mut self.package) {
                    package.dependencies.push(dependency);
                }
            }
            "remotePackage" => {
                if let Some(draft) = self.package.take()
                    && !draft.path.is_empty()
                {
                    self.packages.push(AndroidRepositoryPackage {
                        path: draft.path,
                        revision: draft.revision,
                        channel: draft.channel,
                        license_id: draft.license_id,
                        dependencies: draft.dependencies,
                        archives: draft.archives,
                    });
                }
            }
            _ => {}
        }
    }

    /// `<revision>` of the package, or the `<min-revision>` of its current dependency. Called
    /// after the component left the stack.
    fn apply_revision_component(&mut self, name: &str, value: &str) {
        let Ok(number) = value.parse::<u64>() else { return };
        let parent = self.stack.last().map(String::as_str);
        let revision = match (parent, &mut self.dependency, &mut self.package) {
            (Some("min-revision"), Some(dependency), _) => dependency.min_revision.as_mut(),
            (Some("revision"), None, Some(package)) => Some(&mut package.revision),
            _ => None,
        };
        let Some(revision) = revision else { return };
        match name {
            "major" => revision.major = number,
            "minor" => revision.minor = number,
            "micro" => revision.micro = number,
            _ => revision.preview = Some(number),
        }
    }

    fn finish_archive(&mut self) {
        let draft = self.archive.take().unwrap_or_default();
        let url = draft.url.as_deref().and_then(|raw| {
            self.base
                .join(raw)
                .inspect_err(|error| {
                    LOG.debug("Android repository archive URL invalid", &[("error", LogValue::error(error))]);
                })
                .ok()
        });
        let (Some(url), Some(size_bytes), Some(sha1)) = (url, draft.size, draft.sha1) else {
            let path = self.package.as_ref().map_or("?", |package| package.path.as_str());
            LOG.debug("Android repository archive skipped (incomplete)", &[("package", LogValue::private(path))]);
            return;
        };
        if let Some(package) = &mut self.package {
            package.archives.push(AndroidRepositoryArchive {
                url,
                size_bytes,
                sha1,
                host_os: draft.host_os,
                host_arch: draft.host_arch,
            });
        }
    }
}

/// Where a repository XML lives and what it is cached as.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AndroidRepositorySource {
    pub cache_file_name: &'static str,
    pub url: &'static str,
    /// What relative archive URLs in this XML resolve against.
    pub base_url: &'static str,
}

impl AndroidRepositorySource {
    pub const REPOSITORY: Self = Self {
        cache_file_name: "repository2-3.xml",
        url: "https://dl.google.com/android/repository/repository2-3.xml",
        base_url: AndroidRepositoryManifest::REPOSITORY_BASE_URL,
    };
    pub const GOOGLE_APIS_SYSTEM_IMAGES: Self = Self {
        cache_file_name: "sys-img2-3-google_apis.xml",
        url: "https://dl.google.com/android/repository/sys-img/google_apis/sys-img2-3.xml",
        base_url: AndroidRepositoryManifest::GOOGLE_APIS_SYSTEM_IMAGES_BASE_URL,
    };
}

/// A repository XML as the server answered it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RepositoryResponse {
    /// `None` when the server says "not modified".
    pub data: Option<Vec<u8>>,
    pub last_modified: Option<SystemTime>,
}

/// Fetches a repository XML.
#[async_trait]
pub trait RepositoryFetch: Send + Sync {
    /// `if_modified_since` is the `Last-Modified` of the copy on disk.
    async fn fetch(
        &self,
        url: &str,
        if_modified_since: Option<SystemTime>,
    ) -> Result<RepositoryResponse, AndroidPackageDownloadError>;
}

pub type WallClock = Arc<dyn Fn() -> SystemTime + Send + Sync>;

pub fn system_wall_clock() -> WallClock {
    Arc::new(SystemTime::now)
}

/// The raw repository XMLs kept under `TRAIL_HOME/cache/android-repository/`, refreshed at most
/// once a day (conditional on `If-Modified-Since`) unless forced. The network is injected.
#[derive(Clone)]
pub struct AndroidRepositoryManifestCache {
    directory: PathBuf,
    fetch: Arc<dyn RepositoryFetch>,
    now: WallClock,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Metadata {
    #[serde(with = "iso8601")]
    checked_at: SystemTime,
    #[serde(default, with = "iso8601_option", skip_serializing_if = "Option::is_none")]
    last_modified: Option<SystemTime>,
    /// When the last refresh failed with a stale copy to fall back on.
    #[serde(default, with = "iso8601_option", skip_serializing_if = "Option::is_none")]
    failed_at: Option<SystemTime>,
}

mod iso8601 {
    use super::*;

    pub fn format(date: SystemTime) -> Result<String, String> {
        let date = OffsetDateTime::from(date);
        let whole = date.replace_nanosecond(0).map_err(|error| error.to_string())?;
        whole.format(&Rfc3339).map_err(|error| error.to_string())
    }

    pub fn parse(text: &str) -> Result<SystemTime, String> {
        OffsetDateTime::parse(text, &Rfc3339).map(SystemTime::from).map_err(|error| error.to_string())
    }

    pub fn serialize<S: serde::Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&format(*date).map_err(serde::ser::Error::custom)?)
    }

    pub fn deserialize<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        parse(&String::deserialize(deserializer)?).map_err(serde::de::Error::custom)
    }
}

mod iso8601_option {
    use super::*;

    pub fn serialize<S: serde::Serializer>(date: &Option<SystemTime>, serializer: S) -> Result<S::Ok, S::Error> {
        match date {
            Some(date) => iso8601::serialize(date, serializer),
            None => serializer.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<Option<SystemTime>, D::Error> {
        Option::<String>::deserialize(deserializer)?
            .map(|text| iso8601::parse(&text).map_err(serde::de::Error::custom))
            .transpose()
    }
}

/// How long ago `date` was; a date in the future counts as just now.
fn age(now: SystemTime, date: SystemTime) -> Duration {
    now.duration_since(date).unwrap_or_default()
}

impl AndroidRepositoryManifestCache {
    pub const REFRESH_INTERVAL: Duration = Duration::from_secs(24 * 60 * 60);
    /// After a failed refresh with a stale copy on disk, how long before the fetch is tried again
    /// (each detection would otherwise wait on two network timeouts).
    pub const FAILED_REFRESH_RETRY_INTERVAL: Duration = Duration::from_secs(120);

    pub fn new(directory: impl Into<PathBuf>, fetch: Arc<dyn RepositoryFetch>, now: WallClock) -> Self {
        Self { directory: directory.into(), fetch, now }
    }

    /// Both XMLs parsed and merged.
    pub async fn load_manifest(
        &self,
        force: bool,
    ) -> Result<AndroidRepositoryManifest, AndroidRepositoryManifestError> {
        let mut merged = AndroidRepositoryManifest::default();
        for source in [AndroidRepositorySource::REPOSITORY, AndroidRepositorySource::GOOGLE_APIS_SYSTEM_IMAGES] {
            let data = self.load(source, force).await?;
            merged = merged.merging(AndroidRepositoryManifest::parse(&data, source.base_url)?);
        }
        Ok(merged)
    }

    /// The XML bytes for `source`: the cached copy when it was checked less than a day ago, else a
    /// (conditional) fetch. A failed fetch falls back to the cached copy; without one it fails.
    pub async fn load(
        &self,
        source: AndroidRepositorySource,
        force: bool,
    ) -> Result<Vec<u8>, AndroidRepositoryManifestError> {
        let cached = self.read_cached(source);
        if !force && let Some((data, meta)) = &cached {
            if age((self.now)(), meta.checked_at) < Self::REFRESH_INTERVAL {
                return Ok(data.clone());
            }
            if let Some(failed_at) = meta.failed_at
                && age((self.now)(), failed_at) < Self::FAILED_REFRESH_RETRY_INTERVAL
            {
                return Ok(data.clone());
            }
        }
        let since = cached.as_ref().and_then(|(_, meta)| meta.last_modified);
        let response = match self.fetch.fetch(source.url, since).await {
            Ok(response) => response,
            Err(error) => {
                let Some((data, mut meta)) = cached else {
                    return Err(AndroidRepositoryManifestError::Fetch(error));
                };
                meta.failed_at = Some((self.now)());
                self.store(source, None, &meta);
                LOG.debug(
                    "Android repository refresh failed, using the cached copy",
                    &[("file", LogValue::public(source.cache_file_name)), ("error", LogValue::error(&error))],
                );
                return Ok(data);
            }
        };
        if let Some(data) = response.data {
            let meta = Metadata { checked_at: (self.now)(), last_modified: response.last_modified, failed_at: None };
            self.store(source, Some(&data), &meta);
            return Ok(data);
        }
        let Some((data, meta)) = cached else {
            return Err(AndroidRepositoryManifestError::NoCachedManifest(source.cache_file_name.to_owned()));
        };
        let meta = Metadata {
            checked_at: (self.now)(),
            last_modified: response.last_modified.or(meta.last_modified),
            failed_at: None,
        };
        self.store(source, None, &meta);
        Ok(data)
    }

    fn data_path(&self, source: AndroidRepositorySource) -> PathBuf {
        self.directory.join(source.cache_file_name)
    }

    fn meta_path(&self, source: AndroidRepositorySource) -> PathBuf {
        self.directory.join(format!("{}.meta.json", source.cache_file_name))
    }

    fn read_cached(&self, source: AndroidRepositorySource) -> Option<(Vec<u8>, Metadata)> {
        let data_path = self.data_path(source);
        if !data_path.exists() {
            return None;
        }
        let read = |path: &Path| std::fs::read(path).map_err(|error| error.to_string());
        let result = read(&data_path).and_then(|data| {
            let meta_path = self.meta_path(source);
            let meta = if meta_path.exists() {
                serde_json::from_slice(&read(&meta_path)?).map_err(|error| error.to_string())?
            } else {
                // Data without metadata: usable, but due for a refresh.
                Metadata { checked_at: UNIX_EPOCH, last_modified: None, failed_at: None }
            };
            Ok((data, meta))
        });
        result
            .inspect_err(|error| {
                LOG.debug(
                    "Android repository cache unreadable, refetching",
                    &[("file", LogValue::public(source.cache_file_name)), ("error", LogValue::private(error))],
                );
            })
            .ok()
    }

    /// Best effort: a copy that cannot be written is only a missed cache hit.
    fn store(&self, source: AndroidRepositorySource, data: Option<&[u8]>, meta: &Metadata) {
        let write = || -> std::io::Result<()> {
            std::fs::create_dir_all(&self.directory)?;
            if let Some(data) = data {
                files::write_atomically(&self.data_path(source), data, &LOG)?;
            }
            files::write_atomically(&self.meta_path(source), &serde_json::to_vec(meta)?, &LOG)
        };
        if let Err(error) = write() {
            LOG.debug(
                "Android repository cache not written",
                &[("file", LogValue::public(source.cache_file_name)), ("error", LogValue::error(&error))],
            );
        }
    }
}
