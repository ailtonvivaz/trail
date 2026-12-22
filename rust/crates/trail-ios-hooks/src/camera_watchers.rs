//! What tells a Camera state to be read again without a timer: the app process exiting and the
//! hooks directory changing. Both are kernel queues; dropping a watch ends it.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use kqueue::{EventFilter, FilterFlag, Watcher};
use tokio::io::Interest;
use tokio::io::unix::AsyncFd;
use trail_base::OwnedTask;
use trail_logging::LogValue;

use crate::LOG;

/// Held while the watch is wanted.
pub type CameraWatch = Box<dyn Send + Sync>;

/// Tells when an app process of the Simulator exits.
pub trait IosCameraProcessExitWatching: Send + Sync {
    fn watch(&self, process_id: i64, on_exit: Box<dyn FnOnce() + Send>) -> CameraWatch;
}

/// Tells when the simulator's hooks directory changes: the app handshake or capture-state file was
/// written.
pub trait IosCameraDirectoryWatching: Send + Sync {
    fn watch(&self, directory: &Path, on_write: Arc<dyn Fn() + Send + Sync>) -> Option<CameraWatch>;
}

/// `EVFILT_PROC`/`NOTE_EXIT`: Simulator app processes belong to the same user, so no privilege is
/// needed. A pid that is already gone fires at once, which is the right answer for it.
#[derive(Debug, Clone, Copy, Default)]
pub struct KqueueCameraProcessExitWatcher;

/// A queue's descriptor, ready once it has an event. A queue is only ever readable.
fn queue(watcher: Watcher) -> std::io::Result<AsyncFd<Watcher>> {
    #[allow(deprecated)]
    AsyncFd::with_interest(watcher, Interest::READABLE)
}

fn arm_process(process_id: i64) -> std::io::Result<AsyncFd<Watcher>> {
    let mut watcher = Watcher::new()?;
    watcher.add_pid(process_id as libc::pid_t, EventFilter::EVFILT_PROC, FilterFlag::NOTE_EXIT)?;
    watcher.watch()?;
    queue(watcher)
}

impl IosCameraProcessExitWatching for KqueueCameraProcessExitWatcher {
    fn watch(&self, process_id: i64, on_exit: Box<dyn FnOnce() + Send>) -> CameraWatch {
        // Armed before returning, so an exit right after this call is not lost.
        let armed = arm_process(process_id);
        Box::new(OwnedTask::spawn(async move {
            match armed {
                Ok(queue) => {
                    if let Err(error) = queue.readable().await {
                        LOG.debug("The camera process watch ended", &[("cause", LogValue::error(&error))]);
                    }
                }
                Err(error) => {
                    LOG.debug("The camera process cannot be watched", &[("cause", LogValue::error(&error))]);
                }
            }
            on_exit();
        }))
    }
}

/// `EVFILT_VNODE`/`NOTE_WRITE` on the simulator's hooks directory.
#[derive(Debug, Clone, Copy, Default)]
pub struct KqueueCameraDirectoryWatcher;

fn arm_directory(directory: &Path) -> std::io::Result<AsyncFd<Watcher>> {
    let mut watcher = Watcher::new()?;
    watcher.add_filename(directory, EventFilter::EVFILT_VNODE, FilterFlag::NOTE_WRITE)?;
    watcher.watch()?;
    queue(watcher)
}

impl IosCameraDirectoryWatching for KqueueCameraDirectoryWatcher {
    fn watch(&self, directory: &Path, on_write: Arc<dyn Fn() + Send + Sync>) -> Option<CameraWatch> {
        let mut armed = match arm_directory(directory) {
            Ok(armed) => armed,
            Err(error) => {
                LOG.debug(
                    "Camera hooks directory watcher could not open directory",
                    &[("cause", LogValue::error(&error))],
                );
                return None;
            }
        };
        let directory: PathBuf = directory.to_owned();
        Some(Box::new(OwnedTask::spawn(async move {
            loop {
                if let Err(error) = armed.readable().await {
                    LOG.debug("The camera directory watch ended", &[("cause", LogValue::error(&error))]);
                    return;
                }
                // Watching again before the callback reads: a later write is not lost.
                armed = match arm_directory(&directory) {
                    Ok(armed) => armed,
                    Err(error) => {
                        LOG.debug("The camera directory watch ended", &[("cause", LogValue::error(&error))]);
                        on_write();
                        return;
                    }
                };
                on_write();
            }
        })))
    }
}
