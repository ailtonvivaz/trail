//! Reads the Sparkle appcast Trail publishes with each release and says whether a newer Trail
//! exists. One piece for the CLI (`trail update`); no poll, it runs only when called.

use std::time::Duration;

use quick_xml::XmlVersion;
use quick_xml::events::{BytesStart, Event};
use reqwest::Url;
use serde::{Deserialize, Serialize};
use trail_client_models::ProductVersion;

pub const DEFAULT_FEED_URL: &str = "https://github.com/ailtonvivaz/trail/releases/latest/download/appcast.xml";
/// Overrides the feed (tests and the end-to-end rehearsal against a local appcast).
pub const FEED_URL_ENVIRONMENT_KEY: &str = "TRAIL_UPDATE_FEED_URL";
pub const DEFAULT_FEED_TIMEOUT: Duration = Duration::from_secs(15);

/// An operating system version as a release's minimum states it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SystemRelease {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
}

impl SystemRelease {
    pub const fn new(major: u64, minor: u64, patch: u64) -> Self {
        Self { major, minor, patch }
    }

    /// One to three dot separated numbers.
    pub fn parse(value: &str) -> Option<Self> {
        let parts: Vec<&str> = value.trim().split('.').collect();
        if parts.len() > 3 {
            return None;
        }
        let numbers: Vec<u64> = parts.iter().map(|part| part.parse().ok()).collect::<Option<_>>()?;
        Some(Self::new(*numbers.first()?, numbers.get(1).copied().unwrap_or(0), numbers.get(2).copied().unwrap_or(0)))
    }

    /// This Mac's version. `None` on another system, whose releases a macOS minimum says nothing
    /// about.
    pub fn host() -> Option<Self> {
        (sysinfo::System::name().as_deref() == Some("Darwin"))
            .then(sysinfo::System::os_version)
            .flatten()
            .and_then(|version| Self::parse(&version))
    }
}

/// One release of a Sparkle appcast.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailUpdateItem {
    /// `sparkle:version`: the build number, which for Trail is the product version (`X.Y.Z`).
    pub version: ProductVersion,
    /// `sparkle:shortVersionString`, when the feed carries it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub short_version: Option<String>,
    #[serde(rename = "downloadURL")]
    pub download_url: String,
    /// The `length` of the enclosure in bytes.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub length: Option<i64>,
    /// `sparkle:minimumSystemVersion`, e.g. `26.3`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minimum_system_version: Option<String>,
    /// `sparkle:channel`; `None` is the default channel, the only one Trail offers.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub channel: Option<String>,
}

impl TrailUpdateItem {
    /// Whether a Mac running `host` can install this release (`sparkle:minimumSystemVersion`). A
    /// missing or unreadable minimum does not block, as in Sparkle; neither does an unknown host.
    pub fn runs_on(&self, host: Option<SystemRelease>) -> bool {
        let minimum = self.minimum_system_version.as_deref().and_then(SystemRelease::parse);
        match (host, minimum) {
            (Some(host), Some(minimum)) => host >= minimum,
            _ => true,
        }
    }
}

/// The installed version against the newest release of the feed.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrailUpdateStatus {
    pub installed: ProductVersion,
    pub latest: ProductVersion,
    pub is_update_available: bool,
    #[serde(rename = "downloadURL")]
    pub download_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub minimum_system_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub length: Option<i64>,
    /// The newest release is newer than the installed one but needs a newer macOS than this Mac runs
    /// (`minimum_system_version`): it is not offered, so `is_update_available` is false.
    pub requires_newer_system: bool,
}

impl TrailUpdateStatus {
    pub fn new(installed: ProductVersion, latest: &TrailUpdateItem, requires_newer_system: bool) -> Self {
        Self {
            is_update_available: installed < latest.version && !requires_newer_system,
            installed,
            latest: latest.version.clone(),
            download_url: latest.download_url.clone(),
            minimum_system_version: latest.minimum_system_version.clone(),
            length: latest.length,
            requires_newer_system,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum TrailUpdateFeedError {
    #[error("The update feed URL \"{0}\" is not valid.")]
    InvalidFeedUrl(String),
    #[error("The update feed could not be reached: {0}")]
    Network(String),
    #[error("The update feed answered HTTP {0}.")]
    HttpStatus(u16),
    #[error("The update feed is malformed: {0}")]
    MalformedFeed(String),
    #[error("The update feed lists no release.")]
    NoItems,
}

const NO_USABLE_ITEM: &str = "no item has a valid X.Y.Z version and a download URL";

/// The feed to read: the override of the environment, or Trail's.
pub fn feed_url(environment: &dyn Fn(&str) -> Option<String>) -> Result<Url, TrailUpdateFeedError> {
    let value = environment(FEED_URL_ENVIRONMENT_KEY)
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| DEFAULT_FEED_URL.to_owned());
    Url::parse(&value).map_err(|_| TrailUpdateFeedError::InvalidFeedUrl(value))
}

/// Downloads the feed and compares its newest release with `installed`.
pub async fn check_for_update(
    installed: ProductVersion,
    environment: &dyn Fn(&str) -> Option<String>,
    timeout: Duration,
    host: Option<SystemRelease>,
) -> Result<TrailUpdateStatus, TrailUpdateFeedError> {
    let url = feed_url(environment)?;
    let data = fetch_feed(url, timeout).await?;
    update_status(installed, &data, host)
}

/// The bytes of the feed at `url`: HTTP, HTTPS or a local file.
pub async fn fetch_feed(url: Url, timeout: Duration) -> Result<Vec<u8>, TrailUpdateFeedError> {
    fn network(error: impl std::fmt::Display) -> TrailUpdateFeedError {
        TrailUpdateFeedError::Network(error.to_string())
    }
    if url.scheme() == "file" {
        let file = url.to_file_path().map_err(|()| network("the file URL names no file of this host"))?;
        return tokio::fs::read(file).await.map_err(network);
    }
    let client = reqwest::Client::builder().connect_timeout(timeout).read_timeout(timeout).build().map_err(network)?;
    let response = client.get(url).header("Accept", "application/xml, text/xml").send().await.map_err(network)?;
    if !response.status().is_success() {
        return Err(TrailUpdateFeedError::HttpStatus(response.status().as_u16()));
    }
    Ok(response.bytes().await.map_err(network)?.to_vec())
}

/// The first item with the highest version.
fn newest<'a>(items: impl Iterator<Item = &'a TrailUpdateItem>) -> Option<&'a TrailUpdateItem> {
    items.reduce(|best, item| if item.version > best.version { item } else { best })
}

/// The status of `installed` against the feed, for a Mac running `host`. The offer is the newest
/// release of the default channel this Mac can run. When a newer release exists that needs a newer
/// macOS, the status says so instead of offering it.
pub fn update_status(
    installed: ProductVersion,
    feed: &[u8],
    host: Option<SystemRelease>,
) -> Result<TrailUpdateStatus, TrailUpdateFeedError> {
    let candidates = default_channel_items(feed)?;
    let Some(latest) = newest(candidates.iter()) else {
        return Err(TrailUpdateFeedError::MalformedFeed(NO_USABLE_ITEM.to_owned()));
    };
    let compatible = newest(candidates.iter().filter(|item| item.runs_on(host)));
    if let Some(compatible) = compatible
        && installed < compatible.version
    {
        return Ok(TrailUpdateStatus::new(installed, compatible, false));
    }
    if installed < latest.version && !latest.runs_on(host) {
        return Ok(TrailUpdateStatus::new(installed, latest, true));
    }
    Ok(TrailUpdateStatus::new(installed, compatible.unwrap_or(latest), false))
}

/// The item with the highest version of the default channel, whatever its position in the feed and
/// the macOS it needs. Items without a valid `X.Y.Z` version or a download URL are skipped, and so
/// are items of another `sparkle:channel`; a feed with items but none usable is malformed.
pub fn newest_item(feed: &[u8]) -> Result<TrailUpdateItem, TrailUpdateFeedError> {
    newest(default_channel_items(feed)?.iter())
        .cloned()
        .ok_or_else(|| TrailUpdateFeedError::MalformedFeed(NO_USABLE_ITEM.to_owned()))
}

fn default_channel_items(feed: &[u8]) -> Result<Vec<TrailUpdateItem>, TrailUpdateFeedError> {
    let raw = parse_appcast(feed).map_err(TrailUpdateFeedError::MalformedFeed)?;
    if raw.is_empty() {
        return Err(TrailUpdateFeedError::NoItems);
    }
    Ok(raw
        .into_iter()
        .filter_map(RawItem::item)
        .filter(|item| item.channel.as_deref().is_none_or(str::is_empty))
        .collect())
}

#[derive(Default)]
struct RawItem {
    version: Option<String>,
    short_version: Option<String>,
    url: Option<String>,
    length: Option<String>,
    minimum_system_version: Option<String>,
    channel: Option<String>,
}

impl RawItem {
    fn item(self) -> Option<TrailUpdateItem> {
        let trimmed = |value: String| value.trim().to_owned();
        let version = self.version.map(trimmed).filter(|version| is_product_version(version))?;
        let url = Url::parse(self.url?.trim()).ok()?;
        Some(TrailUpdateItem {
            version: ProductVersion::new(version),
            short_version: self.short_version.map(trimmed),
            download_url: url.to_string(),
            length: self.length.and_then(|length| length.trim().parse().ok()),
            minimum_system_version: self.minimum_system_version.map(trimmed),
            channel: self.channel.map(trimmed),
        })
    }
}

fn is_product_version(value: &str) -> bool {
    let parts: Vec<&str> = value.split('.').collect();
    parts.len() == 3 && parts.iter().all(|part| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit()))
}

#[derive(Default)]
struct Appcast {
    items: Vec<RawItem>,
    current: Option<RawItem>,
    text: String,
    depth: usize,
    roots: usize,
}

impl Appcast {
    fn open(&mut self, element: &BytesStart<'_>) -> Result<(), String> {
        if self.depth == 0 {
            self.roots += 1;
            if self.roots > 1 {
                return Err("more than one root element".to_owned());
            }
        }
        self.depth += 1;
        self.text.clear();
        let mut attributes = Vec::new();
        for attribute in element.attributes() {
            let attribute = attribute.map_err(|error| error.to_string())?;
            let value = attribute.normalized_value(XmlVersion::Implicit1_0).map_err(|error| error.to_string())?;
            attributes.push((attribute.key.as_ref().to_vec(), value.into_owned()));
        }
        match element.name().as_ref() {
            b"item" => self.current = Some(RawItem::default()),
            b"enclosure" => {
                if let Some(current) = &mut self.current {
                    let value = |name: &str| {
                        attributes.iter().find(|(key, _)| key == name.as_bytes()).map(|(_, value)| value.clone())
                    };
                    current.url = value("url");
                    current.length = value("length");
                    if let Some(version) = value("sparkle:version") {
                        current.version = Some(version);
                    }
                    if let Some(short) = value("sparkle:shortVersionString") {
                        current.short_version = Some(short);
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn close(&mut self, name: &[u8]) {
        self.depth = self.depth.saturating_sub(1);
        let text = std::mem::take(&mut self.text);
        if name == b"item" {
            self.items.extend(self.current.take());
            return;
        }
        let Some(current) = &mut self.current else { return };
        match name {
            b"sparkle:version" => current.version = Some(text),
            b"sparkle:shortVersionString" => current.short_version = Some(text),
            b"sparkle:minimumSystemVersion" => current.minimum_system_version = Some(text),
            b"sparkle:channel" => current.channel = Some(text),
            _ => {}
        }
    }
}

/// External entities are never read: only the five of XML and character references resolve.
fn parse_appcast(data: &[u8]) -> Result<Vec<RawItem>, String> {
    let mut reader = quick_xml::Reader::from_reader(data);
    let mut appcast = Appcast::default();
    let mut buffer = Vec::new();
    loop {
        match reader.read_event_into(&mut buffer).map_err(|error| error.to_string())? {
            Event::Start(element) => appcast.open(&element)?,
            Event::Empty(element) => {
                appcast.open(&element)?;
                appcast.close(element.name().as_ref());
            }
            Event::End(element) => appcast.close(element.name().as_ref()),
            Event::Text(text) => {
                let text = text.decode().map_err(|error| error.to_string())?;
                if appcast.depth == 0 && !text.trim().is_empty() {
                    return Err("text outside the root element".to_owned());
                }
                appcast.text.push_str(&text);
            }
            Event::CData(text) => appcast.text.push_str(&text.decode().map_err(|error| error.to_string())?),
            Event::GeneralRef(reference) => {
                let character = reference.resolve_char_ref().map_err(|error| error.to_string())?;
                match character {
                    Some(character) => appcast.text.push(character),
                    None => {
                        let name = reference.decode().map_err(|error| error.to_string())?;
                        let text = quick_xml::escape::resolve_xml_entity(&name)
                            .ok_or_else(|| "undefined entity".to_owned())?;
                        appcast.text.push_str(text);
                    }
                }
            }
            Event::Eof => break,
            _ => {}
        }
        buffer.clear();
    }
    if appcast.depth != 0 || appcast.roots == 0 {
        return Err("unreadable XML".to_owned());
    }
    Ok(appcast.items)
}
