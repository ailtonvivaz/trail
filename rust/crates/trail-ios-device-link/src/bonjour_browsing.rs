use std::collections::BTreeMap;

use async_trait::async_trait;
use trail_base::EventStream;

const SERVICE_TYPE: &str = "_apple-mobdev2._tcp";

/// One `_apple-mobdev2._tcp` advertisement: the service and the TXT values the pair-record match
/// needs.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosBonjourAdvertisement {
    pub name: String,
    pub service_type: String,
    pub domain: String,
    pub identifier: String,
    /// Every TXT value whose key starts with `authTag` (a phone may carry more than one).
    pub auth_tags: Vec<String>,
}

impl IosBonjourAdvertisement {
    pub fn new(name: impl Into<String>, identifier: impl Into<String>, auth_tags: Vec<String>) -> Self {
        Self {
            name: name.into(),
            service_type: SERVICE_TYPE.to_owned(),
            domain: "local.".to_owned(),
            identifier: identifier.into(),
            auth_tags,
        }
    }

    /// What the instance `name` advertises with these TXT entries; `None` without an `identifier`.
    pub(crate) fn from_txt(name: &str, entries: impl IntoIterator<Item = (String, String)>) -> Option<Self> {
        let mut entries: BTreeMap<String, String> = entries.into_iter().collect();
        let identifier = entries.remove("identifier")?;
        let auth_tags =
            entries.into_iter().filter(|(key, _)| key.starts_with("authTag")).map(|(_, value)| value).collect();
        Some(Self::new(name, identifier, auth_tags))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosBonjourBrowserState {
    Ready,
    /// The Local Network permission is denied (or not granted yet): the browser sees nothing.
    LocalNetworkDenied,
    /// A transient problem: the system keeps the browser and resumes it.
    Failed(String),
    /// The browser stopped for good: its stream ends; the owner starts a new one.
    Terminated(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosBonjourBrowserEvent {
    Added(IosBonjourAdvertisement),
    Changed(IosBonjourAdvertisement),
    Removed { name: String },
    State(IosBonjourBrowserState),
}

pub trait IosBonjourBrowsing: Send + Sync {
    /// Starts browsing; the stream ends after `stop()`.
    fn start(&self) -> EventStream<IosBonjourBrowserEvent>;
    fn stop(&self);
}

#[async_trait]
pub trait IosServiceResolving: Send + Sync {
    /// The IPv4 address of the advertised service, `None` when it does not resolve in time.
    async fn resolve_ipv4(&self, advertisement: &IosBonjourAdvertisement) -> Option<String>;
}

/// The entries of a TXT record: each one is a length byte and `key=value`. The first of a repeated
/// key wins; an entry that is not UTF-8 or has no value is skipped.
#[cfg(any(test, target_os = "macos"))]
pub(crate) fn txt_entries(mut record: &[u8]) -> BTreeMap<String, String> {
    let mut entries = BTreeMap::new();
    while let Some((&length, rest)) = record.split_first() {
        let Some((entry, rest)) = rest.split_at_checked(usize::from(length)) else { break };
        if let Some((key, value)) = std::str::from_utf8(entry).ok().and_then(|entry| entry.split_once('=')) {
            entries.entry(key.to_owned()).or_insert_with(|| value.to_owned());
        }
        record = rest;
    }
    entries
}
