//! Watches folders by the names in them, without reading any content.

use std::collections::BTreeSet;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::Duration;

use futures_util::future::select_all;
use trail_base::{Buffering, EventStream, SharedClock, event_stream};
use trail_host::DirectoryWatch;
use trail_logging::{Area, LogValue, Logger};

use crate::files::nearest_existing;

static LOG: Logger = Logger::new(Area::Android, "setup.watcher");

/// How often the names are compared where the system does not tell of changes.
const WATCH_INTERVAL: Duration = Duration::from_secs(1);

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
                    not_watched(&folder, &error);
                    BTreeSet::new()
                });
            (folder, listed)
        })
        .collect()
}

/// The folders standing for the targets now, each told by the system when its names change. `None`
/// where the system has no such events.
fn watches(targets: &[PathBuf]) -> Option<Vec<DirectoryWatch>> {
    let folders: BTreeSet<PathBuf> = targets.iter().map(|target| nearest_existing(target)).collect();
    let mut started = Vec::new();
    for folder in folders {
        match DirectoryWatch::start(&folder) {
            Ok(watch) => started.push(watch),
            Err(error) if error.kind() == ErrorKind::Unsupported => return None,
            Err(error) => not_watched(&folder, &error),
        }
    }
    Some(started)
}

fn not_watched(folder: &Path, error: &std::io::Error) {
    LOG.debug(
        "Folder could not be watched",
        &[("path", LogValue::private(folder.display())), ("error", LogValue::error(error))],
    );
}

/// Signals when names change in any target, until the stream is dropped. Call inside a Tokio
/// runtime.
pub(crate) fn watch_names(targets: Vec<PathBuf>, clock: SharedClock) -> EventStream<()> {
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let producer = sender.clone();
    let task = match watches(&targets) {
        Some(started) => tokio::spawn(follow_events(targets, started, move || {
            producer.send(());
        })),
        None => {
            let known = names(&targets);
            tokio::spawn(compare_names(targets, known, clock, move || {
                producer.send(());
            }))
        }
    }
    .abort_handle();
    sender.on_termination(move |_| task.abort());
    stream
}

/// Any event signals and resolves the folders again, so one that appears later is picked up.
async fn follow_events(targets: Vec<PathBuf>, mut started: Vec<DirectoryWatch>, changed: impl Fn()) {
    while !started.is_empty() {
        let (event, _, _) = select_all(started.iter_mut().map(|watch| Box::pin(watch.next()))).await;
        if let Err(error) = event {
            LOG.debug("Folder events failed", &[("error", LogValue::error(&error))]);
            return;
        }
        // The new watches stand before the old ones go: no change falls between them.
        let Some(next) = watches(&targets) else { return };
        started = next;
        changed();
    }
}

async fn compare_names(targets: Vec<PathBuf>, mut known: Names, clock: SharedClock, changed: impl Fn()) {
    loop {
        clock.sleep_for(WATCH_INTERVAL).await;
        let current = names(&targets);
        if current != known {
            known = current;
            changed();
        }
    }
}
