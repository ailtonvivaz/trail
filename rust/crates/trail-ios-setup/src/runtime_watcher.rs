//! Signals when a Simulator runtime may have been installed or removed outside Trail (Xcode's
//! Components pane, `xcodebuild -downloadPlatform` in a terminal, `simctl runtime delete`).
//!
//! CoreSimulator keeps no file Trail may read for this, so the signal is the directory entries of the
//! places runtimes land: the disk images (`Images`, with its `images.plist`), the mounted volumes
//! (`Volumes`) and the downloaded assets (`MobileAsset`). Only the top level of each folder is watched
//! and stamped (entry names, inode, size, modification time): no content is read and nothing is
//! scanned, since a runtime is gigabytes. A folder that does not exist (or that Trail cannot open) is
//! covered by its nearest existing parent.
//!
//! A runtime install is a burst of writes, so one event waits for the settle time before the folders
//! are stamped again; the stream yields only when a stamp changed.

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use futures_util::FutureExt as _;
use futures_util::future::select_all;
use trail_base::{Buffering, EventStream, event_stream};
use trail_host::DirectoryWatch;
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Ios, "runtime-watch");

pub struct IosSimulatorRuntimeWatcher;

#[derive(Debug, PartialEq, Eq)]
struct EntryStamp {
    inode: u64,
    size: u64,
    modified_seconds: i64,
    modified_nanoseconds: i64,
}

type Stamp = BTreeMap<PathBuf, BTreeMap<OsString, EntryStamp>>;

impl IosSimulatorRuntimeWatcher {
    pub const DEFAULT_FOLDERS: [&'static str; 3] = [
        "/Library/Developer/CoreSimulator/Images",
        "/Library/Developer/CoreSimulator/Volumes",
        "/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime",
    ];
    /// An install writes for minutes in bursts; one look after this much quiet.
    pub const SETTLE: Duration = Duration::from_secs(1);

    /// A stream that yields once per settled batch of changes (latest-only) until it is dropped,
    /// which closes every descriptor. Call inside a Tokio runtime.
    pub fn changes(folders: Vec<PathBuf>, settle: Duration) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut watches = arm(&folders);
        let mut known = stamp(&folders);
        let producer = sender.clone();
        let task = tokio::spawn(async move {
            loop {
                next_event(&mut watches).await;
                tokio::time::sleep(settle).await;
                // A folder may have appeared or been replaced: watch what exists now.
                watches = arm(&folders);
                let current = stamp(&folders);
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
}

fn arm(folders: &[PathBuf]) -> Vec<DirectoryWatch> {
    let mut watched = BTreeSet::new();
    let mut watches = Vec::new();
    for folder in folders {
        let target = if folder.is_dir() { Some(folder.as_path()) } else { nearest_existing_ancestor(folder) };
        let Some(target) = target else {
            LOG.debug(
                "Runtime folder and its ancestors are missing",
                &[("folder", LogValue::private(folder.display()))],
            );
            continue;
        };
        if !watched.insert(target) {
            continue;
        }
        match DirectoryWatch::start(target) {
            Ok(watch) => watches.push(watch),
            // Unreadable (a protected folder): the other folders still signal.
            Err(error) => LOG.debug(
                "Runtime folder could not be watched",
                &[("folder", LogValue::private(target.display())), ("error", LogValue::error(&error))],
            ),
        }
    }
    watches
}

/// Waits for any watch to report; never returns when none is left.
async fn next_event(watches: &mut Vec<DirectoryWatch>) {
    while !watches.is_empty() {
        let (outcome, index) = {
            let (outcome, index, _) = select_all(watches.iter_mut().map(|watch| watch.next().boxed())).await;
            (outcome, index)
        };
        match outcome {
            Ok(_) => return,
            Err(error) => {
                LOG.debug("A runtime folder watch failed", &[("error", LogValue::error(&error))]);
                drop(watches.swap_remove(index));
            }
        }
    }
    std::future::pending::<()>().await;
}

/// Top-level entries of each folder by their metadata only; a folder that cannot be listed counts as
/// empty.
fn stamp(folders: &[PathBuf]) -> Stamp {
    let mut result = Stamp::new();
    for folder in folders.iter().filter(|folder| folder.is_dir()) {
        let listed = match std::fs::read_dir(folder) {
            Ok(listed) => listed,
            Err(error) => {
                LOG.debug(
                    "Runtime folder could not be listed",
                    &[("folder", LogValue::private(folder.display())), ("error", LogValue::error(&error))],
                );
                continue;
            }
        };
        let entries = listed.filter_map(|entry| {
            let entry = entry
                .inspect_err(|error| LOG.debug("Runtime entry unreadable", &[("error", LogValue::error(error))]))
                .ok()?;
            // Does not follow a link. An entry that is gone by now is not one of the folder's.
            let info = entry.metadata().ok()?;
            let stamp = EntryStamp {
                inode: info.ino(),
                size: info.size(),
                modified_seconds: info.mtime(),
                modified_nanoseconds: info.mtime_nsec(),
            };
            Some((entry.file_name(), stamp))
        });
        result.insert(folder.clone(), entries.collect());
    }
    result
}

fn nearest_existing_ancestor(path: &Path) -> Option<&Path> {
    path.ancestors().skip(1).find(|ancestor| ancestor.parent().is_some() && ancestor.is_dir())
}
