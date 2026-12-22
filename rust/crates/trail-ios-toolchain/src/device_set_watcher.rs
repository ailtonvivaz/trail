use std::collections::{BTreeMap, BTreeSet};
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use kqueue::{EventFilter, FilterFlag, Watcher};
use tokio::io::Interest;
use tokio::io::unix::AsyncFd;
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Ios, "device-set-watch");

/// A boot rewrites several files in a row: one re-arm and one look per burst.
const SETTLE: Duration = Duration::from_millis(50);

/// CoreSimulator's default device set, the one `simctl` and Xcode use.
pub fn default_ios_simulator_device_set() -> PathBuf {
    std::env::home_dir().unwrap_or_default().join("Library/Developer/CoreSimulator/Devices")
}

/// Signals when CoreSimulator's device set may have changed. See [`ios_device_set_changes`].
pub fn ios_simulator_device_set_changes() -> EventStream<()> {
    ios_device_set_changes(&default_ios_simulator_device_set(), &std::env::home_dir().unwrap_or_default())
}

/// Signals when the device set may have changed, from the host files CoreSimulator writes:
/// `device_set.plist` and each device's folder and `device.plist` (whose `state` key moves on boot
/// and shutdown). A device created or deleted adds or removes a folder there. No process is spawned
/// and CoreSimulator is not asked.
///
/// Each folder is watched for entries created, removed or renamed (a plist written atomically lands
/// by rename), each plist for writes in place. Every burst watches again, so new devices and
/// replaced files are followed. A device set that does not exist yet is covered by its nearest
/// existing ancestor, never above `boundary`.
///
/// An event is a signal only when what discovery reads changed: the device folders present and the
/// plists' identity, size and modification time. A write under a device's `data` folder (apps,
/// caches) touches none of them.
///
/// The stream keeps only the latest signal; dropping it closes every descriptor. Needs a Tokio
/// runtime.
pub fn ios_device_set_changes(device_set: &Path, boundary: &Path) -> EventStream<()> {
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let watch = DeviceSetWatch { device_set: device_set.to_owned(), boundary: boundary.to_owned() };
    // Watching before the caller goes on: a change right after this call is not lost.
    match watch.arm() {
        Ok(armed) => {
            let stamp = watch.stamp();
            let task = tokio::spawn(watch.follow(armed, stamp, sender.clone()));
            sender.on_termination(move |_| task.abort());
        }
        Err(error) => LOG.debug("The device set cannot be watched", &[("cause", LogValue::error(&error))]),
    }
    stream
}

#[derive(Debug, PartialEq, Eq)]
struct FileStamp {
    inode: u64,
    size: u64,
    modified: (i64, i64),
}

/// What discovery reads of the set, as far as the file system shows it.
#[derive(Debug, Default, PartialEq, Eq)]
struct SetStamp {
    devices: BTreeSet<String>,
    files: BTreeMap<PathBuf, FileStamp>,
}

struct DeviceSetWatch {
    device_set: PathBuf,
    boundary: PathBuf,
}

impl DeviceSetWatch {
    async fn follow(self, mut armed: AsyncFd<Watcher>, mut stamp: SetStamp, sender: EventSender<()>) {
        loop {
            match armed.readable().await {
                Ok(mut ready) => {
                    while ready.get_inner().poll(None).is_some() {}
                    ready.clear_ready();
                }
                Err(error) => {
                    LOG.debug("The device set watch ended", &[("cause", LogValue::error(&error))]);
                    return;
                }
            }
            tokio::time::sleep(SETTLE).await;
            // Watches the current folders and files first, then compares: a write that lands in
            // between is either seen by the comparison or fires the new watch.
            armed = match self.arm() {
                Ok(armed) => armed,
                Err(error) => {
                    LOG.debug("The device set watch ended", &[("cause", LogValue::error(&error))]);
                    return;
                }
            };
            let current = self.stamp();
            if current != stamp {
                stamp = current;
                sender.send(());
            }
        }
    }

    fn arm(&self) -> std::io::Result<AsyncFd<Watcher>> {
        let mut watcher = Watcher::new()?;
        let folder = FilterFlag::NOTE_WRITE | FilterFlag::NOTE_DELETE | FilterFlag::NOTE_RENAME;
        let file = folder | FilterFlag::NOTE_EXTEND;
        let mut add = |path: &Path, flags| {
            if let Err(error) = watcher.add_filename(path, EventFilter::EVFILT_VNODE, flags) {
                LOG.debug(
                    "A device set path cannot be watched",
                    &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
                );
            }
        };
        if self.device_set.is_dir() {
            add(&self.device_set, folder);
            let set_file = self.device_set.join("device_set.plist");
            if set_file.exists() {
                add(&set_file, file);
            }
            for udid in self.device_folders() {
                let device = self.device_set.join(udid);
                add(&device, folder);
                let device_file = device.join("device.plist");
                if device_file.exists() {
                    add(&device_file, file);
                }
            }
        } else if let Some(ancestor) = self.nearest_existing_ancestor() {
            add(ancestor, folder);
        } else {
            LOG.debug(
                "The device set and its ancestors are missing",
                &[("folder", LogValue::private(self.device_set.display()))],
            );
        }
        watcher.watch()?;
        // The watcher owns its queue descriptor until it is dropped. A queue is only ever
        // readable: asking for writability is refused.
        #[allow(deprecated)]
        AsyncFd::with_interest(watcher, Interest::READABLE)
    }

    fn stamp(&self) -> SetStamp {
        if !self.device_set.is_dir() {
            return SetStamp::default();
        }
        let devices = self.device_folders();
        let paths = devices.iter().map(|udid| self.device_set.join(udid).join("device.plist"));
        let files = std::iter::once(self.device_set.join("device_set.plist"))
            .chain(paths)
            .filter_map(|path| {
                // A file that is not there has no stamp.
                let info = std::fs::metadata(&path).ok()?;
                let modified = (info.mtime(), info.mtime_nsec());
                Some((path, FileStamp { inode: info.ino(), size: info.size(), modified }))
            })
            .collect();
        SetStamp { devices, files }
    }

    /// The device folders of the set (named by UDID); `.DS_Store` and other files are not devices.
    fn device_folders(&self) -> BTreeSet<String> {
        match std::fs::read_dir(&self.device_set) {
            Ok(entries) => entries
                .flatten()
                .filter(|entry| entry.path().is_dir())
                .filter_map(|entry| entry.file_name().into_string().ok())
                .filter(|name| is_uuid(name))
                .collect(),
            Err(error) => {
                LOG.debug(
                    "The device set cannot be listed",
                    &[("folder", LogValue::private(self.device_set.display())), ("cause", LogValue::error(&error))],
                );
                BTreeSet::new()
            }
        }
    }

    fn nearest_existing_ancestor(&self) -> Option<&Path> {
        self.device_set
            .ancestors()
            .skip(1)
            .take_while(|path| path.starts_with(&self.boundary))
            .find(|path| path.is_dir())
    }
}

/// `8-4-4-4-12` hexadecimal digits.
fn is_uuid(text: &str) -> bool {
    let groups: Vec<&str> = text.split('-').collect();
    groups.iter().map(|group| group.len()).eq([8, 4, 4, 4, 12])
        && groups.concat().bytes().all(|byte| byte.is_ascii_hexdigit())
}
