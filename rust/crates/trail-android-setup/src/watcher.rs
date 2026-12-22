//! Watches folders by the names in them, without reading any content.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::time::Duration;

use trail_base::{Buffering, EventStream, SharedClock, event_stream};
use trail_logging::{Area, LogValue, Logger};

use crate::files::nearest_existing;

static LOG: Logger = Logger::new(Area::Android, "setup.watcher");

/// How often the names are compared.
pub const WATCH_INTERVAL: Duration = Duration::from_secs(1);

type Names = BTreeSet<(PathBuf, BTreeSet<std::ffi::OsString>)>;

/// The names in each target; a nonexistent target stands for its nearest existing parent, so a
/// folder that appears later (the image path, a first AVD) is picked up.
fn names(targets: &[PathBuf]) -> Names {
    targets
        .iter()
        .map(|target| {
            let folder = nearest_existing(target);
            let listed = std::fs::read_dir(&folder)
                .map(|entries| entries.flatten().map(|entry| entry.file_name()).collect())
                .unwrap_or_else(|error| {
                    LOG.debug(
                        "Folder could not be watched",
                        &[("path", LogValue::private(folder.display())), ("error", LogValue::error(&error))],
                    );
                    BTreeSet::new()
                });
            (folder, listed)
        })
        .collect()
}

/// Signals when names change in any target, until the stream is dropped. Call inside a Tokio
/// runtime.
pub(crate) fn watch_names(targets: Vec<PathBuf>, clock: SharedClock) -> EventStream<()> {
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let mut known = names(&targets);
    let producer = sender.clone();
    let task = tokio::spawn(async move {
        loop {
            clock.sleep_for(WATCH_INTERVAL).await;
            let current = names(&targets);
            if current != known {
                known = current;
                producer.send(());
            }
        }
    })
    .abort_handle();
    sender.on_termination(move |_| task.abort());
    stream
}
