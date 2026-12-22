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

#[cfg(not(target_os = "macos"))]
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

#[cfg(all(test, target_os = "macos"))]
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
