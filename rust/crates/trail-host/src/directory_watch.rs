//! Being told when a folder's entries change, instead of reading it on a timer.

use std::io;
use std::path::Path;

/// What happened to a watched folder.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DirectoryWatchEvent {
    /// An entry was added, removed or renamed inside it.
    Changed,
    /// The folder itself moved or was removed: this watch sees nothing more, and a new one must be
    /// started on the path.
    MovedOrRemoved,
}

/// A watch on one folder, alive until dropped. Needs a Tokio runtime.
pub struct DirectoryWatch {
    inner: platform::Inner,
}

impl DirectoryWatch {
    /// Starts watching `directory`. Fails `Unsupported` on a host with no folder events.
    pub fn start(directory: &Path) -> io::Result<Self> {
        Ok(Self { inner: platform::start(directory)? })
    }

    /// Waits for the next change; `MovedOrRemoved` wins over `Changed` when both arrived together.
    pub async fn next(&mut self) -> io::Result<DirectoryWatchEvent> {
        platform::next(&mut self.inner).await
    }
}

#[cfg(target_os = "macos")]
mod platform {
    use std::io;
    use std::path::Path;

    use kqueue::{EventData, EventFilter, FilterFlag, Vnode, Watcher};
    use tokio::io::Interest;
    use tokio::io::unix::AsyncFd;

    use super::DirectoryWatchEvent;

    pub(super) struct Inner(AsyncFd<Watcher>);

    pub(super) fn start(directory: &Path) -> io::Result<Inner> {
        let mut watcher = Watcher::new()?;
        watcher.add_filename(
            directory,
            EventFilter::EVFILT_VNODE,
            FilterFlag::NOTE_WRITE | FilterFlag::NOTE_DELETE | FilterFlag::NOTE_RENAME,
        )?;
        watcher.watch()?;
        // The watcher owns its queue descriptor until it is dropped, which is all `AsyncFd`
        // needs to stay sound. A queue is only ever readable: asking for writability is refused.
        #[allow(deprecated)]
        let registered = AsyncFd::with_interest(watcher, Interest::READABLE)?;
        Ok(Inner(registered))
    }

    pub(super) async fn next(inner: &mut Inner) -> io::Result<DirectoryWatchEvent> {
        loop {
            let mut ready = inner.0.readable().await?;
            let mut outcome = None;
            while let Some(event) = ready.get_inner().poll(None) {
                match event.data {
                    EventData::Vnode(Vnode::Delete | Vnode::Rename | Vnode::Revoke) => {
                        outcome = Some(DirectoryWatchEvent::MovedOrRemoved);
                    }
                    EventData::Vnode(_) => {
                        outcome = outcome.or(Some(DirectoryWatchEvent::Changed));
                    }
                    EventData::Error(error) => return Err(error),
                    _ => {}
                }
            }
            ready.clear_ready();
            if let Some(event) = outcome {
                return Ok(event);
            }
        }
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use std::io;
    use std::os::fd::{AsFd, AsRawFd, RawFd};
    use std::path::Path;

    use nix::errno::Errno;
    use nix::sys::inotify::{AddWatchFlags, InitFlags, Inotify};
    use tokio::io::Interest;
    use tokio::io::unix::AsyncFd;

    use super::DirectoryWatchEvent;

    struct Queue(Inotify);

    impl AsRawFd for Queue {
        fn as_raw_fd(&self) -> RawFd {
            self.0.as_fd().as_raw_fd()
        }
    }

    pub(super) struct Inner(AsyncFd<Queue>);

    pub(super) fn start(directory: &Path) -> io::Result<Inner> {
        let queue = Inotify::init(InitFlags::IN_NONBLOCK | InitFlags::IN_CLOEXEC)?;
        let changes = AddWatchFlags::IN_CREATE
            | AddWatchFlags::IN_DELETE
            | AddWatchFlags::IN_MOVED_FROM
            | AddWatchFlags::IN_MOVED_TO
            | AddWatchFlags::IN_DELETE_SELF
            | AddWatchFlags::IN_MOVE_SELF;
        queue.add_watch(directory, changes | AddWatchFlags::IN_ONLYDIR)?;
        // The queue owns its descriptor until it is dropped, which is all `AsyncFd` needs to stay
        // sound.
        #[allow(deprecated)]
        let registered = AsyncFd::with_interest(Queue(queue), Interest::READABLE)?;
        Ok(Inner(registered))
    }

    pub(super) async fn next(inner: &mut Inner) -> io::Result<DirectoryWatchEvent> {
        // `IN_IGNORED` ends every watch the system takes away, an unmounted disk's included.
        let gone = AddWatchFlags::IN_DELETE_SELF | AddWatchFlags::IN_MOVE_SELF | AddWatchFlags::IN_IGNORED;
        loop {
            let mut ready = inner.0.readable().await?;
            let mut outcome = None;
            loop {
                match ready.get_inner().0.read_events() {
                    // A queue that overflowed says so with an event of its own: a change.
                    Ok(events) => {
                        for event in events {
                            if event.mask.intersects(gone) {
                                outcome = Some(DirectoryWatchEvent::MovedOrRemoved);
                            } else {
                                outcome = outcome.or(Some(DirectoryWatchEvent::Changed));
                            }
                        }
                    }
                    Err(Errno::EAGAIN) => break,
                    Err(Errno::EINTR) => {}
                    Err(error) => return Err(error.into()),
                }
            }
            ready.clear_ready();
            if let Some(event) = outcome {
                return Ok(event);
            }
        }
    }
}

#[cfg(windows)]
mod platform {
    use std::io;
    use std::path::Path;

    use tokio::sync::mpsc;
    use trail_windows::{FolderChange, FolderWatch};

    use super::DirectoryWatchEvent;

    pub(super) struct Inner {
        changes: mpsc::UnboundedReceiver<DirectoryWatchEvent>,
        _watch: FolderWatch,
    }

    pub(super) fn start(directory: &Path) -> io::Result<Inner> {
        let (sender, changes) = mpsc::unbounded_channel();
        let watch = FolderWatch::start(directory, move |change| {
            let event = match change {
                FolderChange::Entries => DirectoryWatchEvent::Changed,
                FolderChange::Gone => DirectoryWatchEvent::MovedOrRemoved,
            };
            // A closed channel has no reader left: the watch is being dropped.
            let _ = sender.send(event);
        })?;
        Ok(Inner { changes, _watch: watch })
    }

    pub(super) async fn next(inner: &mut Inner) -> io::Result<DirectoryWatchEvent> {
        // Nothing more comes once the folder is gone.
        let mut event = inner.changes.recv().await.unwrap_or(DirectoryWatchEvent::MovedOrRemoved);
        while let Ok(later) = inner.changes.try_recv() {
            if later == DirectoryWatchEvent::MovedOrRemoved {
                event = later;
            }
        }
        Ok(event)
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
mod platform {
    use std::io;
    use std::path::Path;

    use super::DirectoryWatchEvent;

    pub(super) struct Inner;

    pub(super) fn start(_: &Path) -> io::Result<Inner> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "folder events are not available on this host"))
    }

    pub(super) async fn next(_: &mut Inner) -> io::Result<DirectoryWatchEvent> {
        std::future::pending().await
    }
}

#[cfg(all(test, any(target_os = "macos", target_os = "linux", windows)))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_new_entry_and_the_folder_going_away_are_both_seen() {
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("owners");
        std::fs::create_dir(&folder).unwrap();
        let mut watch = DirectoryWatch::start(&folder).unwrap();
        std::fs::write(folder.join("device.lock"), b"").unwrap();
        assert_eq!(watch.next().await.unwrap(), DirectoryWatchEvent::Changed);
        std::fs::rename(&folder, root.path().join("moved")).unwrap();
        assert_eq!(watch.next().await.unwrap(), DirectoryWatchEvent::MovedOrRemoved);
    }
}
