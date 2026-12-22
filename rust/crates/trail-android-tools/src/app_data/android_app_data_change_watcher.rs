//! The change signal of an application's data on Android.
//!
//! toybox `inotifyd` runs as the application (`run-as`), so the kernel tells which of its data
//! folders changed; a file observer in the Runner cannot see another app's sandbox. A
//! SharedPreferences write, a SQLite `-wal` write and a folder born in the data root all arrive as
//! one line each (`<event>\t<folder>\t<name>`); a file inside a sub-folder of a watched folder does
//! not, so every source folder is watched itself. A folder that does not exist makes `inotifyd`
//! exit, so the remote script lists only the folders present. `adb shell -tt` ties the remote
//! `inotifyd` to the local `adb`: without a pty it outlives the observation until its next event.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use tokio::task::AbortHandle;
use trail_android::command::AndroidCommand;
use trail_android::{
    AndroidApplicationContextEventStreamOpening, AndroidSubprocessApplicationContextEventStreamOpener,
};
use trail_base::{Buffering, EventSender, EventStream, OwnedTask, SharedClock, event_stream};
use trail_logging::{Area, LogValue, Logger};

use super::android_app_data_shell::{ALLOWED_DIRECTORIES as CONTENT_DIRECTORIES, run_as};

static LOG: Logger = Logger::new(Area::Android, "app-data.changes");

/// Folders whose children are the content folders: a birth or a removal there changes which folders
/// must be watched, so the watcher ends and the observation opens it again. Only the names listed
/// count: apps write and rename plain files in both all the time.
const STRUCTURE_DIRECTORIES: [(&str, &[&str]); 2] =
    [(".", &["shared_prefs", "databases", "files"]), ("files", &["mmkv"])];

/// modify, close-after-write, create, delete, moved from/to (SharedPreferences renames its backup),
/// the folder itself deleted or moved, and "unwatchable".
const CONTENT_MASK: &str = "cwndmyDMx";
/// Only what changes the folder set.
const STRUCTURE_MASK: &str = "ndmyDMx";

/// MMKV writes through a memory map, and the kernel reports no inotify event for a write made that
/// way. Its files coming and going are events; its values changing are not. The content of an MMKV
/// source is read on this cadence while somebody observes it: the `android_mmkv_mmap` poll
/// exception.
pub const ANDROID_MMKV_READ_INTERVAL: Duration = Duration::from_secs(3);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AndroidAppDataInotifyEvent {
    /// A file in a source folder changed: read again.
    Content,
    /// A folder came or went, or a watched folder itself is gone: read again and reopen.
    Structure,
}

pub struct AndroidAppDataInotify;

impl AndroidAppDataInotify {
    /// The remote command for `adb shell -tt`: one argument, run as the application, `exec` so the
    /// pty's hang-up reaches `inotifyd` itself.
    pub fn remote_command(application_id: &str) -> String {
        let content = CONTENT_DIRECTORIES.join(" ");
        let structure = STRUCTURE_DIRECTORIES.map(|(folder, _)| folder).join(" ");
        let watch = |folders: &str, mask: &str| {
            format!(r#"for d in {folders}; do [ -d "$d" ] && set -- "$@" "$d:{mask}"; done"#)
        };
        let script =
            ["set --", &watch(&content, CONTENT_MASK), &watch(&structure, STRUCTURE_MASK), r#"exec inotifyd - "$@""#]
                .join("; ");
        run_as(application_id, &script, &[])
    }

    fn fields(line: &str) -> Option<Vec<&str>> {
        let fields: Vec<&str> = line.trim().split('\t').collect();
        (fields.len() >= 2 && !fields[0].is_empty()).then_some(fields)
    }

    /// Whether `line` is an `inotifyd -` event line at all, as opposed to a diagnostic on the merged
    /// stderr (`run-as` refusing, `inotifyd` complaining).
    pub fn is_event_line(line: &str) -> bool {
        Self::fields(line).is_some_and(|fields| fields[0].chars().all(|letter| "acew0rDMuoxndmy".contains(letter)))
    }

    /// Classifies one `inotifyd -` line (`<events>\t<folder>[\t<name>]`, a pty adds `\r`); `None`
    /// for anything else (a diagnostic, a plain file in a structure folder).
    pub fn event(line: &str) -> Option<AndroidAppDataInotifyEvent> {
        let fields = Self::fields(line)?;
        let (events, folder) = (fields[0], fields[1]);
        if let Some((_, children)) = STRUCTURE_DIRECTORIES.iter().find(|(structure, _)| *structure == folder) {
            // The structure folder itself went away, or one of the content folders came or went.
            return fields
                .get(2)
                .is_none_or(|name| children.contains(name))
                .then_some(AndroidAppDataInotifyEvent::Structure);
        }
        if !CONTENT_DIRECTORIES.contains(&folder) {
            return None;
        }
        // The watched folder itself deleted, moved or unwatchable: its watch is gone.
        Some(if events.contains(['D', 'M', 'x']) {
            AndroidAppDataInotifyEvent::Structure
        } else {
            AndroidAppDataInotifyEvent::Content
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidAppDataWatchKey {
    pub serial: String,
    pub boot_identity: String,
    pub application_id: String,
}

struct Watch {
    /// Tells this watch from a later one under the same key: a reader that ends late must not stop
    /// its successor.
    generation: u64,
    subscribers: HashMap<u64, EventSender<()>>,
    stop_stream: Arc<dyn Fn() + Send + Sync>,
    reader: AbortHandle,
}

#[derive(Default)]
struct State {
    watches: HashMap<AndroidAppDataWatchKey, Watch>,
    next_id: u64,
}

/// One `inotifyd` per (boot, application), shared by every App Data observation of that application
/// and alive only while one subscribes. A content event signals every subscriber; a structure event
/// signals them and ends their streams, so each observation opens the signal again against the new
/// folders.
pub struct AndroidAppDataChangeHub {
    opener: Arc<dyn AndroidApplicationContextEventStreamOpening>,
    state: Mutex<State>,
}

impl AndroidAppDataChangeHub {
    pub fn shared() -> Arc<Self> {
        static SHARED: LazyLock<Arc<AndroidAppDataChangeHub>> = LazyLock::new(|| {
            // A burst (a migration, many commits) only says "read again": drop, never fail.
            AndroidAppDataChangeHub::new(Arc::new(AndroidSubprocessApplicationContextEventStreamOpener::new(
                "Android App Data inotifyd",
                256,
                false,
            )))
        });
        SHARED.clone()
    }

    pub fn new(opener: Arc<dyn AndroidApplicationContextEventStreamOpening>) -> Arc<Self> {
        Arc::new(Self { opener, state: Mutex::default() })
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn changes(self: &Arc<Self>, key: &AndroidAppDataWatchKey, adb_path: &Path) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut state = self.state();
        state.next_id += 1;
        let id = state.next_id;
        let (hub, watched) = (Arc::downgrade(self), key.clone());
        sender.on_termination(move |_| {
            if let Some(hub) = hub.upgrade() {
                hub.unsubscribe(id, &watched);
            }
        });
        if let Some(watch) = state.watches.get_mut(key) {
            watch.subscribers.insert(id, sender);
            return stream;
        }
        let remote = AndroidAppDataInotify::remote_command(&key.application_id);
        let lines = self
            .opener
            .open(AndroidCommand::new(adb_path, ["-s", key.serial.as_str(), "shell", "-tt", remote.as_str()]));
        let stop_stream = lines.canceller();
        let (hub, watched) = (self.clone(), key.clone());
        let reader = tokio::spawn(async move {
            let mut lines = lines.lines;
            let reason = loop {
                let line = match lines.next().await {
                    Ok(Some(line)) => line,
                    Ok(None) => break "ended",
                    Err(error) => {
                        LOG.debug(
                            "App Data watcher stream failed",
                            &[
                                ("applicationId", LogValue::private(&watched.application_id)),
                                ("error", LogValue::error(&error)),
                            ],
                        );
                        break "failed";
                    }
                };
                match AndroidAppDataInotify::event(&line) {
                    Some(AndroidAppDataInotifyEvent::Content) => hub.signal(&watched, id),
                    Some(AndroidAppDataInotifyEvent::Structure) => {
                        hub.signal(&watched, id);
                        break "folders changed";
                    }
                    // A plain file in a structure folder: nothing App Data reads.
                    None if AndroidAppDataInotify::is_event_line(&line) => {}
                    // `run-as` refused (not debuggable) or `inotifyd` complained: the stream ends
                    // right after, and the observation reopens it on its backoff.
                    None => LOG.debug(
                        "App Data watcher printed a non-event line",
                        &[
                            ("applicationId", LogValue::private(&watched.application_id)),
                            ("line", LogValue::private(&line)),
                        ],
                    ),
                }
            };
            hub.finish(&watched, id, reason);
        })
        .abort_handle();
        let subscribers = HashMap::from([(id, sender)]);
        state.watches.insert(key.clone(), Watch { generation: id, subscribers, stop_stream, reader });
        LOG.debug(
            "App Data watcher started",
            &[("serial", LogValue::id(&key.serial)), ("applicationId", LogValue::private(&key.application_id))],
        );
        stream
    }

    fn signal(&self, key: &AndroidAppDataWatchKey, generation: u64) {
        let state = self.state();
        if let Some(watch) = state.watches.get(key).filter(|watch| watch.generation == generation) {
            for subscriber in watch.subscribers.values() {
                subscriber.send(());
            }
        }
    }

    /// Ends the watch and every subscriber's stream (each observation opens it again).
    fn finish(&self, key: &AndroidAppDataWatchKey, generation: u64, reason: &'static str) {
        let watch = {
            let mut state = self.state();
            if state.watches.get(key).is_none_or(|watch| watch.generation != generation) {
                return;
            }
            state.watches.remove(key)
        };
        let Some(watch) = watch else { return };
        Self::stopped(key, &watch, reason);
        // Outside the lock: a stream that ends unsubscribes.
        for subscriber in watch.subscribers.values() {
            subscriber.finish();
        }
    }

    fn unsubscribe(&self, id: u64, key: &AndroidAppDataWatchKey) {
        let last = {
            let mut state = self.state();
            let Some(watch) = state.watches.get_mut(key) else { return };
            if watch.subscribers.remove(&id).is_none() || !watch.subscribers.is_empty() {
                return;
            }
            state.watches.remove(key)
        };
        if let Some(watch) = last {
            watch.reader.abort();
            Self::stopped(key, &watch, "no subscriber");
        }
    }

    fn stopped(key: &AndroidAppDataWatchKey, watch: &Watch, reason: &'static str) {
        (watch.stop_stream)();
        LOG.debug(
            "App Data watcher stopped",
            &[
                ("serial", LogValue::id(&key.serial)),
                ("applicationId", LogValue::private(&key.application_id)),
                ("reason", LogValue::public(reason)),
            ],
        );
    }
}

/// A signal every [`ANDROID_MMKV_READ_INTERVAL`] until the consumer stops.
pub(super) fn mmkv_ticks(application_id: &str, clock: SharedClock) -> EventStream<()> {
    LOG.debug(
        "MMKV source read on a timer: a last-resort poll, inotify does not see writes through mmap",
        &[
            ("applicationId", LogValue::private(application_id)),
            ("pollException", LogValue::public("android_mmkv_mmap")),
        ],
    );
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let ticks = sender.clone();
    let task = OwnedTask::spawn(async move {
        loop {
            clock.sleep_for(ANDROID_MMKV_READ_INTERVAL).await;
            ticks.send(());
        }
    });
    sender.on_termination(move |_| task.cancel());
    stream
}

/// `primary` and `extra` as one signal that ends when `primary` ends (the folder set changed: the
/// observation opens both again).
pub(super) fn merged_ending_with_first(mut primary: EventStream<()>, mut extra: EventStream<()>) -> EventStream<()> {
    let (sender, merged) = event_stream(Buffering::Newest(1));
    let relayed = sender.clone();
    let relay = OwnedTask::spawn(async move {
        let mut has_extra = true;
        loop {
            tokio::select! {
                signal = primary.next() => match signal {
                    Some(()) => { relayed.send(()); }
                    None => break,
                },
                signal = extra.next(), if has_extra => match signal {
                    Some(()) => { relayed.send(()); }
                    None => has_extra = false,
                },
            }
        }
        relayed.finish();
    });
    sender.on_termination(move |_| relay.cancel());
    merged
}
