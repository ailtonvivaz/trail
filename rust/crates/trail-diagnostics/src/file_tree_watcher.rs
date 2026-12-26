//! Watches a folder of the host through the operating system's folder events: no process spawned
//! and no read in between. A signal means "read again"; the observation drops an unchanged
//! reading.

use notify::{Event, RecommendedWatcher, RecursiveMode, Watcher};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;
use tokio::sync::mpsc;
use trail_base::{Buffering, EventSender, EventStream, OwnedTask, SharedClock, event_stream};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Tools, "folder-watch");

/// How long the changes after a signal are gathered into the next one.
const COALESCE: Duration = Duration::from_millis(200);

/// What the watch reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FileTreeDepth {
    /// Every file below the folder; `ignoring` drops paths under those relative prefixes
    /// (`"tmp/"`). For a folder an app writes into (App Data).
    Files { ignoring: Vec<String> },
    /// Only the folder's own entries: an item added, removed or renamed in it, not a write
    /// inside one of them. For a gallery whose items are written while they record (Captures).
    Entries,
}

pub trait FileTreeWatching: Send + Sync {
    /// Signals until the returned stream is dropped; `None` where the host has no folder events. A
    /// watch that cannot start finishes at once (the folder is gone): the caller's safety read
    /// still covers it.
    fn changes(&self, folder: &Path, depth: FileTreeDepth, label: &str) -> Option<EventStream<()>>;
}

pub struct FileTreeWatcher {
    clock: SharedClock,
}

impl FileTreeWatcher {
    pub fn new(clock: SharedClock) -> Self {
        Self { clock }
    }

    /// False where the host has no folder events: a topic keeps a short safety read there.
    pub fn is_available() -> bool {
        cfg!(any(target_os = "macos", target_os = "linux", target_os = "windows"))
    }

    /// The path the folder events report for `folder`: the real path. A folder that does not exist
    /// yet keeps its normalized path.
    pub fn canonical_path(folder: &Path) -> PathBuf {
        std::fs::canonicalize(folder).unwrap_or_else(|_| normalized(folder))
    }

    /// Whether a batch of changed `paths` under `root` (canonical) is worth a signal at `depth`.
    /// At `Entries` depth a path names the folder that changed.
    pub fn is_relevant(paths: &[PathBuf], root: &Path, depth: &FileTreeDepth) -> bool {
        paths.iter().any(|path| {
            // A path outside the folder is the folder itself moved or removed: read again.
            let Ok(relative) = path.strip_prefix(root) else { return true };
            match depth {
                FileTreeDepth::Files { ignoring } => {
                    let relative = relative.to_string_lossy().replace(std::path::MAIN_SEPARATOR, "/");
                    !ignoring.iter().any(|prefix| relative.starts_with(prefix))
                }
                FileTreeDepth::Entries => relative.as_os_str().is_empty(),
            }
        })
    }
}

fn normalized(path: &Path) -> PathBuf {
    let mut result = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                result.pop();
            }
            other => result.push(other),
        }
    }
    result
}

/// The folders that changed, as `is_relevant` reads them: at `Entries` depth an event on a direct
/// child is a change of the folder itself.
fn changed_paths(event: Event, root: &Path, depth: &FileTreeDepth) -> Vec<PathBuf> {
    match depth {
        FileTreeDepth::Files { .. } => event.paths,
        FileTreeDepth::Entries => event
            .paths
            .into_iter()
            .map(|path| if path.parent() == Some(root) { root.to_path_buf() } else { path })
            .collect(),
    }
}

fn start(root: &Path, depth: FileTreeDepth, signals: mpsc::Sender<()>) -> notify::Result<RecommendedWatcher> {
    let mode = match depth {
        FileTreeDepth::Files { .. } => RecursiveMode::Recursive,
        FileTreeDepth::Entries => RecursiveMode::NonRecursive,
    };
    let watched = root.to_path_buf();
    let mut watcher = notify::recommended_watcher(move |result: notify::Result<Event>| {
        let relevant = match result {
            // Reading a file is not a change.
            Ok(event) if event.kind.is_access() => false,
            // Events were lost: only reading again is safe.
            Ok(event) if event.need_rescan() => true,
            Ok(event) => FileTreeWatcher::is_relevant(&changed_paths(event, &watched, &depth), &watched, &depth),
            Err(error) => {
                LOG.debug("Folder watch reported an error", &[("error", LogValue::error(&error))]);
                true
            }
        };
        if relevant {
            // A full channel already holds the wake-up; a closed one has no reader left.
            let _ = signals.try_send(());
        }
    })?;
    watcher.watch(root, mode)?;
    Ok(watcher)
}

/// Signals the first change at once and gathers those of the next moments into one more. The
/// watcher lives as long as this task.
async fn relay(
    _watcher: RecommendedWatcher,
    mut changed: mpsc::Receiver<()>,
    sender: EventSender<()>,
    clock: SharedClock,
) {
    while changed.recv().await.is_some() {
        sender.send(());
        clock.sleep_for(COALESCE).await;
    }
    sender.finish();
}

impl FileTreeWatching for FileTreeWatcher {
    fn changes(&self, folder: &Path, depth: FileTreeDepth, label: &str) -> Option<EventStream<()>> {
        if !Self::is_available() {
            return None;
        }
        let root = Self::canonical_path(folder);
        let (sender, changes) = event_stream(Buffering::Newest(1));
        let (signals, changed) = mpsc::channel(1);
        match start(&root, depth, signals) {
            Ok(watcher) => {
                let task = OwnedTask::spawn(relay(watcher, changed, sender.clone(), self.clock.clone()));
                sender.on_termination(move |_| drop(task));
            }
            Err(error) => {
                LOG.debug(
                    "Folder watch could not start",
                    &[
                        ("path", LogValue::private(root.display())),
                        ("watcher", LogValue::private(label)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                sender.finish();
            }
        }
        Some(changes)
    }
}
