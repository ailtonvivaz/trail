//! The `commandLink` topic.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use trail_base::{Buffering, ContinuousRuntimeClock, EventSender, EventStream, OwnedTask, event_stream};
use trail_client::installation::{NativeInstallation, TrailCommandLink};
use trail_diagnostics::{FileTreeDepth, FileTreeWatcher, FileTreeWatching};
use trail_logging::{Area, LogValue, Logger};

use super::{global_state, signaled_feed};
use crate::observations::ObservationTopicDescriptor;

static LOG: Logger = Logger::new(Area::Daemon, "command-link-signals");

/// `commandLink` (global, state): the managed `trail` command link in the user's terminal folder,
/// evaluated against this daemon's installation. A client can re-evaluate it locally. Events
/// only, no timer: the link's folder is watched (an entry comes, goes or is renamed) and so is the
/// folder of the link's target (the Trail it points to removed, moved or replaced). A folder that
/// does not exist is watched through its nearest existing parent. Where the host has no folder
/// events the topic reads once.
pub(super) fn command_link(link: TrailCommandLink) -> ObservationTopicDescriptor {
    let watcher: Arc<dyn FileTreeWatching> = Arc::new(FileTreeWatcher::new(ContinuousRuntimeClock::shared()));
    global_state("commandLink", move |_| {
        let (watched, read, watcher) = (link.clone(), link.clone(), watcher.clone());
        signaled_feed(
            "commandLink",
            None,
            Duration::from_millis(150),
            move || changes(&watched, &watcher).unwrap_or_else(finished),
            move || {
                let link = read.clone();
                async move { Ok(link.status(None)) }
            },
        )
    })
}

fn finished() -> EventStream<()> {
    let (sender, signals) = event_stream(Buffering::Newest(1));
    sender.finish();
    signals
}

/// `None` where the host has no folder events or the link has no location (a development build
/// without `TRAIL_COMMAND_LINK_DIR`).
fn changes(link: &TrailCommandLink, watcher: &Arc<dyn FileTreeWatching>) -> Option<EventStream<()>> {
    link.location()?;
    let (wake, mut wakes) = event_stream(Buffering::Newest(1));
    // The first watchers start before this returns: the observation subscribes to the signals
    // before its first read, so a change right after that read is never missed.
    let mut watching = Watching::new(watched_folders(link), watcher.as_ref(), &wake);
    if watching.forwarders.is_empty() {
        LOG.debug("Command link folder could not be watched", &[]);
        return None;
    }
    let (sender, signals) = event_stream(Buffering::Newest(1));
    let relayed = sender.clone();
    let (link, watcher) = (link.clone(), watcher.clone());
    let task = OwnedTask::spawn(async move {
        while wakes.next().await.is_some() {
            relayed.send(());
            // What is worth watching follows the link: a new target, a folder that now exists.
            let desired = watched_folders(&link);
            if desired == watching.requested {
                continue;
            }
            watching = Watching::new(desired, watcher.as_ref(), &wake);
            // Started after the change that moved it: read once more for what came in between.
            relayed.send(());
        }
    });
    sender.on_termination(move |_| drop(task));
    Some(signals)
}

/// One watch per folder, each forwarding into the same signal until dropped.
struct Watching {
    /// What was asked for, watched or not: compared with the next wish, so a folder that cannot be
    /// watched does not restart every watch on each change.
    requested: Vec<PathBuf>,
    forwarders: Vec<OwnedTask<()>>,
}

impl Watching {
    fn new(folders: Vec<PathBuf>, watcher: &dyn FileTreeWatching, wake: &EventSender<()>) -> Self {
        let mut forwarders = Vec::new();
        for folder in &folders {
            let Some(mut signals) = watcher.changes(folder, FileTreeDepth::Entries, "command-link") else {
                LOG.debug("Command link folder could not be watched", &[("path", LogValue::private(folder.display()))]);
                continue;
            };
            let wake = wake.clone();
            forwarders.push(OwnedTask::spawn(async move {
                while signals.next().await.is_some() {
                    wake.send(());
                }
            }));
        }
        Self { requested: folders, forwarders }
    }
}

/// The folders whose entries tell the link changed: its own folder and the folder of its target,
/// each through its nearest existing parent while it does not exist.
fn watched_folders(link: &TrailCommandLink) -> Vec<PathBuf> {
    let mut folders = Vec::new();
    if let Some(folder) = link.location().as_deref().and_then(Path::parent) {
        folders.push(nearest_existing_folder(folder));
    }
    // A native update replaces the selector without touching the PATH entry. Watch its
    // parent as well, so installing or moving the entire root also refreshes this topic.
    if let Some(root) = link.native_root() {
        let mut watch = |folder: &Path| {
            let existing = nearest_existing_folder(folder);
            if !folders.contains(&existing) {
                folders.push(existing);
            }
        };
        watch(&root);
        if let Some(parent) = root.parent() {
            watch(parent);
        }
        if root.join("installation.json").is_file() {
            let versions = root.join("versions");
            watch(&versions);
            match NativeInstallation::at(&root) {
                Ok(installation) => watch(&versions.join(installation.receipt.active)),
                Err(error) => {
                    LOG.debug("No active native Trail package to watch", &[("error", LogValue::error(&error))])
                }
            }
        }
    }
    let Some(target) = link.link_target() else { return folders };
    // Inside an app bundle, every folder up to the one that holds the `.app`: trashing the bundle
    // removes the whole chain at once, and only the folder that holds it sees that as an entry
    // going away.
    let bundle =
        target.ancestors().find(|path| path.file_name().is_some_and(|name| name.to_string_lossy().ends_with(".app")));
    let last = bundle.unwrap_or(&target).parent();
    for folder in target.ancestors().skip(1) {
        let existing = nearest_existing_folder(folder);
        if !folders.contains(&existing) {
            folders.push(existing);
        }
        if Some(folder) == last {
            break;
        }
    }
    folders
}

/// `folder` itself when it exists, otherwise the closest parent that does.
fn nearest_existing_folder(folder: &Path) -> PathBuf {
    folder.ancestors().find(|path| path.is_dir()).unwrap_or(folder).to_path_buf()
}

#[cfg(all(test, unix))]
mod tests {
    use std::collections::HashMap;
    use std::fs;
    use std::os::unix::fs::symlink;

    use super::*;

    fn link(folder: &Path) -> TrailCommandLink {
        let key = TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY.to_owned();
        let environment = HashMap::from([(key, folder.to_string_lossy().into_owned())]);
        TrailCommandLink::new(folder, environment, true, None)
    }

    #[test]
    fn a_missing_folder_is_watched_through_its_nearest_parent() {
        let home = tempfile::tempdir().unwrap();
        assert_eq!(watched_folders(&link(&home.path().join("local/bin"))), [home.path()]);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn watches_the_selector_even_when_the_terminal_link_is_missing() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().join(".local/lib/trail");
        fs::create_dir_all(&root).unwrap();
        let link = TrailCommandLink::new(home.path(), HashMap::new(), false, None);
        let folders = watched_folders(&link);
        assert!(folders.contains(&root));
        assert!(folders.contains(&home.path().join(".local/lib")));
    }

    #[test]
    fn a_link_into_an_app_watches_every_folder_up_to_the_one_that_holds_it() {
        let home = tempfile::tempdir().unwrap();
        let (bin, macos) = (home.path().join("bin"), home.path().join("Apps/Trail.app/Contents/MacOS"));
        fs::create_dir_all(&bin).unwrap();
        fs::create_dir_all(&macos).unwrap();
        fs::write(macos.join("trail"), "").unwrap();
        symlink(macos.join("trail"), bin.join("trail")).unwrap();

        let apps = home.path().join("Apps");
        let bundle = apps.join("Trail.app");
        assert_eq!(watched_folders(&link(&bin)), [bin, macos, bundle.join("Contents"), bundle, apps]);
    }

    #[tokio::test]
    async fn installing_the_link_signals_a_change() {
        let home = tempfile::tempdir().unwrap();
        let folder = fs::canonicalize(home.path()).unwrap();
        let watcher: Arc<dyn FileTreeWatching> = Arc::new(FileTreeWatcher::new(ContinuousRuntimeClock::shared()));
        let mut signals = changes(&link(&folder), &watcher).unwrap();

        symlink("/nowhere/trail", folder.join("trail")).unwrap();

        let signal = tokio::time::timeout(Duration::from_secs(10), signals.next()).await;
        assert_eq!(signal, Ok(Some(())));
    }
}
