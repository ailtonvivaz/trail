//! A watch on a host folder of a simulator that may not exist yet.

use std::path::{Path, PathBuf};

use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_host::paths::standardized;
use trail_host::{DirectoryWatch, DirectoryWatchEvent};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

/// Signals when the entries of `target` change. Until it exists, its nearest existing ancestor
/// (never above `boundary`) is watched, and the watch moves down as the folder appears.
/// `is_relevant` drops events that did not change what the caller cares about (a sibling file
/// written in the same folder).
///
/// The stream keeps only the latest signal; dropping it ends the watch. Needs a Tokio runtime.
pub fn ios_simulator_folder_changes(
    target: &Path,
    boundary: &Path,
    is_relevant: impl Fn() -> bool + Send + 'static,
) -> EventStream<()> {
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let folders = Folders { target: standardized(target), boundary: standardized(boundary) };
    // Watching before the caller goes on: a change right after this call is not lost.
    let armed = folders.arm();
    let task = tokio::spawn(folders.follow(armed, is_relevant, sender.clone()));
    sender.on_termination(move |_| task.abort());
    stream
}

struct Folders {
    target: PathBuf,
    boundary: PathBuf,
}

struct Armed {
    watching: PathBuf,
    watch: DirectoryWatch,
}

impl Folders {
    /// Watches the folder, or its nearest existing ancestor.
    fn arm(&self) -> Option<Armed> {
        let mut folder = self.target.as_path();
        while !folder.exists() {
            let above_boundary = folder.as_os_str().len() <= self.boundary.as_os_str().len();
            match folder.parent() {
                Some(parent) if !above_boundary => folder = parent,
                _ => {
                    LOG.debug("Application inventory folder and ancestors missing; no watch", &[]);
                    return None;
                }
            }
        }
        match DirectoryWatch::start(folder) {
            Ok(watch) => Some(Armed { watching: folder.to_path_buf(), watch }),
            Err(error) => {
                LOG.debug("Application inventory folder not watchable", &[("cause", LogValue::error(&error))]);
                None
            }
        }
    }

    /// Holds the sender until the consumer goes away, also when there is nothing left to watch.
    async fn follow(self, mut armed: Option<Armed>, is_relevant: impl Fn() -> bool + Send, sender: EventSender<()>) {
        while let Some(current) = armed.as_mut() {
            let event = match current.watch.next().await {
                Ok(event) => event,
                Err(error) => {
                    LOG.debug("A folder watch ended", &[("cause", LogValue::error(&error))]);
                    break;
                }
            };
            let watching = current.watching.clone();
            // The folder appeared below an ancestor, or was replaced: watch it again.
            if watching != self.target || event == DirectoryWatchEvent::MovedOrRemoved || !watching.exists() {
                armed = self.arm();
            }
            if (watching == self.target || self.target.exists()) && is_relevant() {
                sender.send(());
            }
        }
        std::future::pending::<()>().await;
    }
}
