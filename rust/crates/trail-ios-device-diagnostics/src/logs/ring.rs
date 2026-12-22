//! What Trail has seen of one physical device's log during one Session generation: the backfill of
//! the device's log is this ring, never the device's archive (building it takes over half a minute
//! and hundreds of MB).
//!
//! It is fed by an open follow and by the passive companion of the application under test, bounded
//! by lines and bytes (the oldest line goes first), and it knows where its coverage starts, so a
//! read says what it could not see instead of looking complete.
//!
//! All times are the host's clock (the moment Trail received the batch): the device's clock may
//! differ, and a lookback is the host's "N seconds ago".

use std::collections::{HashMap, HashSet, VecDeque};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use trail_diagnostics::{LogBackfillLimits, LogEntry};
use trail_ios_device_contracts::{IosDeviceLogBatch, IosDeviceLogsConnection};

use crate::{
    IosDeviceApplicationProcessResolver, IosDeviceDiagnosticsClock, IosDeviceLogRecordMapper, IosDeviceToolsPolicy,
};

/// One entry the device sent, mapped; `pid` is the process that wrote it and `process_path` is its
/// executable path.
#[derive(Debug, Clone)]
pub struct IosDeviceLogRingItem {
    pub pid: u32,
    pub process_path: Option<String>,
    pub entry: LogEntry,
}

/// An open source of lines. A `pid` of `None` is the whole device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDeviceLogRingFeed {
    id: u64,
    pub pid: Option<u32>,
}

/// What a read of the ring found.
#[derive(Debug, Clone)]
pub struct IosDeviceLogRingRead {
    /// Oldest first, at most the requested limit.
    pub entries: Vec<LogEntry>,
    /// Entries of the scope inside the lookback that the requested limit left out.
    pub limited_count: usize,
    /// Lines the ring saw but could not keep because they break the public bounds.
    pub rejected_count: usize,
    /// Entries left out because the response's raw-byte bound ended first.
    pub byte_limited_count: usize,
    /// The start of the stretch Trail has been seeing this scope without a gap, up to the read.
    pub coverage_start: SystemTime,
    /// The host's clock at the read.
    pub read_at: SystemTime,
}

struct Stored {
    received_at: SystemTime,
    pid: u32,
    process_path: Option<String>,
    /// `None`: the line broke the public bounds and was not kept (it still counts as dropped).
    entry: Option<LogEntry>,
    bytes: usize,
}

#[derive(Default)]
struct State {
    stored: VecDeque<Stored>,
    bytes: usize,
    evicted_through: Option<SystemTime>,
    next_feed_id: u64,
    feeds: HashMap<u64, (Option<u32>, SystemTime)>,
    recent_order: VecDeque<(SystemTime, u64)>,
    recent_keys: HashSet<u64>,
}

pub struct IosDeviceLogRing {
    maximum_lines: usize,
    maximum_bytes: usize,
    now: IosDeviceDiagnosticsClock,
    state: Mutex<State>,
}

impl IosDeviceLogRing {
    /// The same line arriving from two feeds (the companion and a follow of the same process) is
    /// kept once, within this window.
    pub const DUPLICATE_WINDOW: Duration = Duration::from_secs(10);
    /// Fixed cost per line on top of its text, so a million empty lines still cost memory.
    pub const LINE_OVERHEAD_BYTES: usize = 128;

    pub fn new(maximum_lines: usize, maximum_bytes: usize, now: IosDeviceDiagnosticsClock) -> Self {
        Self { maximum_lines: maximum_lines.max(1), maximum_bytes: maximum_bytes.max(1), now, state: Mutex::default() }
    }

    /// The ring of the generation `connection` belongs to, created on first use with the policy's
    /// bounds. The connection owns it, so a new generation starts with an empty ring and nothing
    /// outlives the connection.
    pub fn of<C: IosDeviceLogsConnection + ?Sized>(
        connection: &C,
        policy: &IosDeviceToolsPolicy,
        now: &IosDeviceDiagnosticsClock,
    ) -> Arc<Self> {
        connection
            .attachments()
            .value(|| Self::new(policy.log_ring_maximum_lines, policy.log_ring_maximum_bytes, now.clone()))
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Starts counting `pid` (`None`: the whole device) as seen from now on. End it with
    /// [`Self::end`].
    pub fn begin(&self, pid: Option<u32>) -> IosDeviceLogRingFeed {
        let at = (self.now)();
        let mut state = self.lock();
        state.next_feed_id += 1;
        let id = state.next_feed_id;
        state.feeds.insert(id, (pid, at));
        IosDeviceLogRingFeed { id, pid }
    }

    pub fn end(&self, feed: IosDeviceLogRingFeed) {
        self.lock().feeds.remove(&feed.id);
    }

    /// Maps and keeps a batch of the device's log channel.
    pub fn append_batch(&self, batch: &IosDeviceLogBatch) {
        self.append(
            batch
                .entries
                .iter()
                .map(|record| IosDeviceLogRingItem {
                    pid: record.pid,
                    process_path: Some(record.process_path.clone()),
                    entry: IosDeviceLogRecordMapper::entry(record),
                })
                .collect(),
        );
    }

    pub fn append(&self, items: Vec<IosDeviceLogRingItem>) {
        if items.is_empty() {
            return;
        }
        let at = (self.now)();
        let mut state = self.lock();
        Self::prune_recent(&mut state, at);
        for item in items {
            let mut hasher = DefaultHasher::new();
            item.entry.raw.hash(&mut hasher);
            let key = hasher.finish();
            if !state.recent_keys.insert(key) {
                continue;
            }
            state.recent_order.push_back((at, key));
            let fits = Self::fits_public_bounds(&item.entry);
            let bytes = if fits {
                item.entry.raw.len() + item.entry.message.len() + Self::LINE_OVERHEAD_BYTES
            } else {
                Self::LINE_OVERHEAD_BYTES
            };
            state.stored.push_back(Stored {
                received_at: at,
                pid: item.pid,
                process_path: item.process_path,
                entry: fits.then_some(item.entry),
                bytes,
            });
            state.bytes += bytes;
        }
        self.evict(&mut state);
    }

    fn evict(&self, state: &mut State) {
        while state.stored.len() > self.maximum_lines || (state.bytes > self.maximum_bytes && state.stored.len() > 1) {
            let Some(oldest) = state.stored.pop_front() else {
                break;
            };
            state.bytes -= oldest.bytes;
            state.evicted_through = Some(oldest.received_at);
        }
    }

    fn prune_recent(state: &mut State, at: SystemTime) {
        let Some(cutoff) = at.checked_sub(Self::DUPLICATE_WINDOW) else {
            return;
        };
        while let Some(&(seen_at, key)) = state.recent_order.front() {
            if seen_at >= cutoff {
                break;
            }
            state.recent_keys.remove(&key);
            state.recent_order.pop_front();
        }
    }

    /// Whether an entry stays inside the limits every backfill response promises: a line past them is
    /// dropped here, once, and counted, instead of failing a later read as a whole.
    pub fn fits_public_bounds(entry: &LogEntry) -> bool {
        let fits = |text: &Option<String>, maximum: usize| text.as_ref().map_or(0, String::len) <= maximum;
        !entry.raw.is_empty()
            && entry.raw.len() <= LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES
            && entry.message.len() <= LogBackfillLimits::MAXIMUM_MESSAGE_BYTES
            && fits(&entry.source_timestamp, LogBackfillLimits::MAXIMUM_SOURCE_TIMESTAMP_BYTES)
            && fits(&entry.source_level, LogBackfillLimits::MAXIMUM_SOURCE_LEVEL_BYTES)
            && fits(&entry.tag, LogBackfillLimits::MAXIMUM_TAG_BYTES)
            && fits(&entry.process, LogBackfillLimits::MAXIMUM_PROCESS_BYTES)
            && fits(&entry.subsystem, LogBackfillLimits::MAXIMUM_SUBSYSTEM_BYTES)
            && fits(&entry.category, LogBackfillLimits::MAXIMUM_CATEGORY_BYTES)
    }

    /// The newest `limit` entries of `process_id` (`None`: the whole device unless `bundle_path` is
    /// given) received since `since`, oldest first, and where the ring's coverage of that scope
    /// starts.
    ///
    /// With a `bundle_path`, entries whose process is the main executable inside that `.app` bundle
    /// also match, so a backfill still returns what Trail saw of an application after its process
    /// exited or restarted.
    pub fn read(
        &self,
        since: SystemTime,
        process_id: Option<u32>,
        bundle_path: Option<&str>,
        limit: usize,
    ) -> IosDeviceLogRingRead {
        let at = (self.now)();
        let state = self.lock();
        let mut matched: Vec<&LogEntry> = Vec::new();
        let mut rejected = 0;
        for stored in &state.stored {
            if stored.received_at < since || !Self::matches_scope(stored, process_id, bundle_path) {
                continue;
            }
            match &stored.entry {
                Some(entry) => matched.push(entry),
                None => rejected += 1,
            }
        }
        let mut kept = Vec::new();
        let mut raw_bytes = 0;
        let mut byte_limited = 0;
        // Newest first, so the raw-byte bound of the response cuts the oldest.
        for entry in matched.iter().rev().take(limit) {
            let raw = entry.raw.len();
            if raw_bytes + raw <= LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES {
                raw_bytes += raw;
                kept.push((*entry).clone());
            } else {
                byte_limited += 1;
            }
        }
        kept.reverse();
        IosDeviceLogRingRead {
            entries: kept,
            limited_count: matched.len().saturating_sub(limit),
            rejected_count: rejected,
            byte_limited_count: byte_limited,
            coverage_start: Self::coverage_start(&state, process_id, at),
            read_at: at,
        }
    }

    fn matches_scope(stored: &Stored, process_id: Option<u32>, bundle_path: Option<&str>) -> bool {
        if process_id.is_none() && bundle_path.is_none() {
            return true;
        }
        if process_id == Some(stored.pid) {
            return true;
        }
        bundle_path.is_some_and(|bundle| {
            IosDeviceApplicationProcessResolver::is_main_executable(stored.process_path.as_deref(), bundle)
        })
    }

    /// The oldest instant from which the scope has been fed without a gap, up to `at`. Nothing
    /// feeding it now means Trail sees nothing now: `at`.
    fn coverage_start(state: &State, process_id: Option<u32>, at: SystemTime) -> SystemTime {
        let first = state
            .feeds
            .values()
            .filter(|(pid, _)| pid.is_none() || (process_id.is_some() && *pid == process_id))
            .map(|(_, since)| *since)
            .min();
        match (first, state.evicted_through) {
            (None, _) => at,
            (Some(first), Some(evicted)) => first.max(evicted),
            (Some(first), None) => first,
        }
    }
}
