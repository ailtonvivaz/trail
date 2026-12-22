//! Watches folders and files for changes with kqueue vnode events.
//!
//! A folder watch alone misses changes: SQLite in WAL mode appends to an existing `-wal` file (no
//! entry of the folder changes), so each present file is watched too. A folder watch sees files
//! created, removed or atomically replaced (plists are written to a temporary file and renamed);
//! every event re-arms, so file watches follow the new inodes. A folder that does not exist yet is
//! covered by its nearest existing ancestor (never above `boundary`) until it appears.
//!
//! An event is a signal only when the watched files changed: their identity, size and modification
//! time (an empty or missing WAL count the same). The permission read itself opens `TCC.db` with
//! `sqlite3`, which may create and remove an empty WAL; without this check each read would signal
//! the next one.

use std::collections::{BTreeMap, HashSet};
use std::fs::{File, OpenOptions};
use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use kqueue::{EventFilter, FilterFlag, Watcher};
use tokio::io::Interest;
use tokio::io::unix::AsyncFd;
use tokio::sync::Notify;
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Ios, "permissions-watch");

/// Events come in bursts (an atomic replace is a create and a rename): one re-arm and one look at
/// the files per burst.
const SETTLE: Duration = Duration::from_millis(50);

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorWatchTarget {
    pub directory: PathBuf,
    pub files: Vec<String>,
}

impl IosSimulatorWatchTarget {
    pub fn new(directory: PathBuf, files: &[&str]) -> Self {
        Self { directory, files: files.iter().map(|file| (*file).to_owned()).collect() }
    }
}

/// What a watched file looks like on disk; equal stamps mean nothing a read sees changed.
#[derive(Debug, PartialEq, Eq)]
struct FileStamp {
    inode: u64,
    size: u64,
    modified: (i64, i64),
}

/// The kqueue and the descriptors it watches, each open for events only.
struct Armed {
    queue: AsyncFd<Watcher>,
    files: Vec<File>,
}

#[derive(Default)]
struct State {
    armed: Option<Arc<Armed>>,
    stopped: bool,
}

struct Shared {
    targets: Vec<IosSimulatorWatchTarget>,
    boundary: PathBuf,
    label: String,
    state: Mutex<State>,
    stop: Notify,
}

#[derive(Clone)]
pub struct IosSimulatorPermissionsChangeWatcher {
    shared: Arc<Shared>,
}

impl IosSimulatorPermissionsChangeWatcher {
    /// The host folders and files behind the permissions the iOS Simulator provider reads.
    pub fn permission_targets(data: &Path) -> Vec<IosSimulatorWatchTarget> {
        vec![
            IosSimulatorWatchTarget::new(data.join("Library/TCC"), &["TCC.db", "TCC.db-wal"]),
            IosSimulatorWatchTarget::new(data.join("Library/Caches/locationd"), &["clients.plist"]),
            IosSimulatorWatchTarget::new(data.join("Library/BulletinBoard"), &["VersionedSectionInfo.plist"]),
        ]
    }

    /// A stream that yields once per batch of changes (latest only) until it is dropped, which
    /// closes every descriptor. Needs a Tokio runtime.
    pub fn open(targets: Vec<IosSimulatorWatchTarget>, boundary: &Path, label: &str) -> EventStream<()> {
        Self::start(targets, boundary, label).0
    }

    /// The same, with the watcher.
    pub fn start(targets: Vec<IosSimulatorWatchTarget>, boundary: &Path, label: &str) -> (EventStream<()>, Self) {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let watcher = Self {
            shared: Arc::new(Shared {
                targets,
                boundary: boundary.to_owned(),
                label: label.to_owned(),
                state: Mutex::default(),
                stop: Notify::new(),
            }),
        };
        // Watching before the caller goes on: a change right after this call is not lost.
        let armed = watcher.rearm();
        let stamps = watcher.stamps();
        let terminated = watcher.clone();
        sender.on_termination(move |_| terminated.stop());
        tokio::spawn(watcher.clone().follow(armed, stamps, sender));
        (stream, watcher)
    }

    /// The number of descriptors open now.
    pub fn open_source_count(&self) -> usize {
        self.state().armed.as_ref().map_or(0, |armed| armed.files.len())
    }

    pub fn stop(&self) {
        {
            let mut state = self.state();
            if state.stopped {
                return;
            }
            state.stopped = true;
            state.armed = None;
        }
        LOG.debug("Permission change watch stopped", &[("label", LogValue::private(&self.shared.label))]);
        self.shared.stop.notify_one();
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.shared.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Re-arms on the current inodes first, then compares the files: a write that lands in
    /// between is either seen by the comparison or fires the new watch.
    async fn follow(
        self,
        mut armed: Option<Arc<Armed>>,
        mut stamps: BTreeMap<PathBuf, FileStamp>,
        sender: EventSender<()>,
    ) {
        while let Some(current) = armed.take() {
            let event = tokio::select! {
                () = self.shared.stop.notified() => break,
                ready = current.queue.readable() => ready.map(|mut ready| {
                    while ready.get_inner().poll(None).is_some() {}
                    ready.clear_ready();
                }),
            };
            if let Err(error) = event {
                LOG.debug("The permission change watch ended", &[("cause", LogValue::error(&error))]);
                break;
            }
            // The state holds the other reference; re-arming closes these descriptors.
            drop(current);
            tokio::select! {
                () = self.shared.stop.notified() => break,
                () = tokio::time::sleep(SETTLE) => {}
            }
            armed = self.rearm();
            let now = self.stamps();
            if now != stamps {
                stamps = now;
                sender.send(());
            }
        }
        drop(armed);
        self.state().armed = None;
        sender.finish();
    }

    fn rearm(&self) -> Option<Arc<Armed>> {
        let mut state = self.state();
        state.armed = None;
        if state.stopped {
            return None;
        }
        match self.arm() {
            Ok(armed) => {
                let armed = Arc::new(armed);
                state.armed = Some(armed.clone());
                Some(armed)
            }
            Err(error) => {
                LOG.debug("Permission sources cannot be watched", &[("cause", LogValue::error(&error))]);
                None
            }
        }
    }

    fn arm(&self) -> std::io::Result<Armed> {
        let mut queue = Watcher::new()?;
        let mut files = Vec::new();
        let mut watched = HashSet::new();
        let folder = FilterFlag::NOTE_WRITE | FilterFlag::NOTE_DELETE | FilterFlag::NOTE_RENAME;
        let file = folder | FilterFlag::NOTE_EXTEND;
        let mut watch = |path: &Path, flags: FilterFlag| {
            if !watched.insert(path.to_owned()) {
                return;
            }
            let opened = OpenOptions::new().read(true).custom_flags(libc::O_EVTONLY).open(path);
            let added = opened.and_then(|opened| {
                queue.add_file(&opened, EventFilter::EVFILT_VNODE, flags)?;
                files.push(opened);
                Ok(())
            });
            if let Err(error) = added {
                LOG.debug(
                    "Permission source not watchable",
                    &[
                        ("label", LogValue::private(&self.shared.label)),
                        ("path", LogValue::private(path.display())),
                        ("cause", LogValue::error(&error)),
                    ],
                );
            }
        };
        for target in &self.shared.targets {
            if target.directory.is_dir() {
                watch(&target.directory, folder);
                for name in &target.files {
                    let path = target.directory.join(name);
                    if path.exists() {
                        watch(&path, file);
                    }
                }
            } else if let Some(ancestor) = self.nearest_existing_ancestor(&target.directory) {
                watch(ancestor, folder);
            } else {
                LOG.debug(
                    "Permission source folder and its ancestors are missing",
                    &[
                        ("label", LogValue::private(&self.shared.label)),
                        ("folder", LogValue::private(target.directory.display())),
                    ],
                );
            }
        }
        queue.watch()?;
        // A queue is only ever readable: asking for writability is refused.
        #[allow(deprecated)]
        let queue = AsyncFd::with_interest(queue, Interest::READABLE)?;
        Ok(Armed { queue, files })
    }

    fn stamps(&self) -> BTreeMap<PathBuf, FileStamp> {
        let mut stamps = BTreeMap::new();
        for target in &self.shared.targets {
            for name in &target.files {
                let path = target.directory.join(name);
                // A file that is not there has no stamp.
                let Ok(info) = std::fs::metadata(&path) else { continue };
                // An empty write-ahead log holds nothing a read sees: same as no log at all.
                if name.ends_with("-wal") && info.size() == 0 {
                    continue;
                }
                let modified = (info.mtime(), info.mtime_nsec());
                stamps.insert(path, FileStamp { inode: info.ino(), size: info.size(), modified });
            }
        }
        stamps
    }

    fn nearest_existing_ancestor<'a>(&self, directory: &'a Path) -> Option<&'a Path> {
        directory
            .ancestors()
            .skip(1)
            .take_while(|path| path.starts_with(&self.shared.boundary))
            .find(|path| path.is_dir())
    }
}
