use std::collections::HashMap;
use std::time::{Duration, SystemTime};

/// Names one entry of an [`ExpectedExitBook`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ExpectedExitToken(u64);

#[derive(Debug, Clone, PartialEq, Eq)]
struct Entry {
    /// `None`: every app of the device (a device restart, an erase).
    application_id: Option<String>,
    from: SystemTime,
    until: Option<SystemTime>,
}

impl Entry {
    fn end(&self) -> SystemTime {
        self.until.unwrap_or(self.from + ExpectedExitBook::MAXIMUM_OPEN)
    }
}

/// Exits Trail itself asked for: `terminate`, `reset`, `uninstall`, a relaunch, a Tool that
/// restarts the app. The daemon opens an entry before acting and settles it when the operation
/// returns; an exit inside an entry's window is never a crash.
#[derive(Debug, Clone, Default)]
pub struct ExpectedExitBook {
    entries: HashMap<u64, Entry>,
    issued: u64,
}

impl ExpectedExitBook {
    /// An entry left open (its operation never settled it) stops covering after this long.
    pub const MAXIMUM_OPEN: Duration = Duration::from_secs(300);
    /// The exit is noticed slightly before the request is recorded only by clock skew between
    /// sources; this much earlier still counts.
    pub const LEAD: Duration = Duration::from_secs(1);
    pub const DEFAULT_GRACE: Duration = Duration::from_secs(2);

    pub fn new() -> Self {
        Self::default()
    }

    pub fn begin(&mut self, application_id: Option<String>, date: SystemTime) -> ExpectedExitToken {
        self.issued += 1;
        self.entries.insert(self.issued, Entry { application_id, from: date, until: None });
        ExpectedExitToken(self.issued)
    }

    /// The operation returned: its exits are expected for `grace` more.
    pub fn settle(&mut self, token: ExpectedExitToken, date: SystemTime, grace: Duration) {
        if let Some(entry) = self.entries.get_mut(&token.0) {
            entry.until = Some(date + grace);
        }
    }

    /// Whether an exit of `application_id` at `date` was asked for. An exit whose app is unknown is
    /// covered only by a device-wide entry.
    ///
    /// Only a process that already ran when Trail asked is covered: one that started after the
    /// request began (the relaunched app, an app opened during an install) and then dies is a
    /// crash. `process_started_at` `None` means the start was never seen (the process predates the
    /// watch), so it ran before any request the watch saw.
    pub fn covers(
        &self,
        application_id: Option<&str>,
        process_started_at: Option<SystemTime>,
        date: SystemTime,
    ) -> bool {
        self.entries.values().any(|entry| {
            let start = entry.from - Self::LEAD;
            if date < start || date > entry.end() {
                return false;
            }
            if process_started_at.is_some_and(|started| started > entry.from) {
                return false;
            }
            entry.application_id.as_deref().is_none_or(|expected| Some(expected) == application_id)
        })
    }

    /// Forgets entries whose window ended before `date`.
    pub fn prune(&mut self, date: SystemTime) {
        self.entries.retain(|_, entry| entry.end() >= date);
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}
