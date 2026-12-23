//! Being told when a folder's entries change, and when the folder itself goes away.
//!
//! Windows tells a folder's watcher nothing when the folder is renamed, only its parent's: both are
//! watched, and a change of the parent is followed by a look at whether the path still names the
//! same folder.
#![allow(unsafe_code)]

use std::fs::File;
use std::io;
use std::mem::zeroed;
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::Path;
use std::ptr::{null, null_mut};
use std::sync::Arc;
use std::sync::mpsc;
use std::thread::JoinHandle;

use windows_sys::Win32::Foundation::{WAIT_FAILED, WAIT_OBJECT_0};
use windows_sys::Win32::Storage::FileSystem::{
    FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OVERLAPPED, FILE_LIST_DIRECTORY, FILE_NOTIFY_CHANGE_DIR_NAME,
    FILE_NOTIFY_CHANGE_FILE_NAME, ReadDirectoryChangesW,
};
use windows_sys::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};
use windows_sys::Win32::System::Threading::{CreateEventW, INFINITE, ResetEvent, SetEvent, WaitForMultipleObjects};

use crate::{EntryIdentity, entry_identity};

/// What happened to a watched folder.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FolderChange {
    /// An entry was added, removed or renamed inside it.
    Entries,
    /// The folder moved or was removed; nothing more is told.
    Gone,
}

/// A watch on one folder, alive until dropped.
pub struct FolderWatch {
    stop: Arc<OwnedHandle>,
    thread: Option<JoinHandle<()>>,
}

impl FolderWatch {
    /// Watches `folder` from the moment this returns, telling `changed` from a thread of its own.
    pub fn start(folder: &Path, changed: impl Fn(FolderChange) + Send + 'static) -> io::Result<Self> {
        let folder = std::path::absolute(folder)?;
        let stop = Arc::new(event()?);
        let stopped = stop.clone();
        let (ready, started) = mpsc::channel();
        // The system drops a thread's requests when it ends, so the one that asks is the one that
        // waits.
        let thread = std::thread::Builder::new().name("trail-folder-watch".to_owned()).spawn(move || {
            let watched = match Watched::start(&folder) {
                Ok(watched) => watched,
                Err(error) => {
                    // The caller waits for this answer and nothing else.
                    let _ = ready.send(Err(error));
                    return;
                }
            };
            let _ = ready.send(Ok(()));
            watched.run(&folder, &stopped, &changed);
        })?;
        let watch = Self { stop, thread: Some(thread) };
        started.recv().map_err(io::Error::other)??;
        Ok(watch)
    }
}

impl Drop for FolderWatch {
    fn drop(&mut self) {
        // SAFETY: the event is open for as long as this value lives. Setting an open event does not
        // fail.
        unsafe { SetEvent(self.stop.as_raw_handle()) };
        if let Some(thread) = self.thread.take() {
            // A panic there was already reported, and there is nothing left to stop.
            let _ = thread.join();
        }
    }
}

struct Watched {
    identity: (u64, u64),
    entries: Request,
    /// `None` for a volume's root, which has no parent and is not renamed.
    parent: Option<Request>,
}

impl Watched {
    fn start(folder: &Path) -> io::Result<Self> {
        let names = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME;
        let mut entries = Request::new(folder, names)?;
        entries.ask()?;
        let mut parent = folder.parent().map(|parent| Request::new(parent, FILE_NOTIFY_CHANGE_DIR_NAME)).transpose()?;
        if let Some(parent) = &mut parent {
            parent.ask()?;
        }
        Ok(Self { identity: name(entry_identity(folder)?), entries, parent })
    }

    fn run(mut self, folder: &Path, stop: &OwnedHandle, changed: &dyn Fn(FolderChange)) {
        loop {
            let mut events = vec![stop.as_raw_handle(), self.entries.event.as_raw_handle()];
            events.extend(self.parent.as_ref().map(|parent| parent.event.as_raw_handle()));
            // SAFETY: every handle is open through the call.
            let woken = unsafe { WaitForMultipleObjects(events.len() as u32, events.as_ptr(), 0, INFINITE) };
            if woken == WAIT_OBJECT_0 {
                return;
            }
            let still_there = woken != WAIT_FAILED
                && if woken == WAIT_OBJECT_0 + 1 {
                    self.entries.take().and_then(|()| self.entries.ask()).is_ok()
                } else {
                    let asked =
                        self.parent.as_mut().is_none_or(|parent| parent.take().and_then(|()| parent.ask()).is_ok());
                    asked && entry_identity(folder).is_ok_and(|found| name(found) == self.identity)
                };
            if !still_there {
                changed(FolderChange::Gone);
                return;
            }
            if woken == WAIT_OBJECT_0 + 1 {
                changed(FolderChange::Entries);
            }
        }
    }
}

/// What names an entry whatever its times.
fn name(identity: EntryIdentity) -> (u64, u64) {
    (identity.volume, identity.index)
}

/// A manual-reset event, not set.
fn event() -> io::Result<OwnedHandle> {
    // SAFETY: takes no pointer that is not null; the handle returned is this function's to own.
    let handle = unsafe { CreateEventW(null(), 1, 0, null()) };
    if handle.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: just created, and nothing else closes it.
    Ok(unsafe { OwnedHandle::from_raw_handle(handle) })
}

/// The request for a folder's next changes. While one is asked, the system owns the buffer and the
/// structure: both stay where they are until it answers or the request is cancelled.
struct Request {
    folder: File,
    filter: u32,
    event: OwnedHandle,
    buffer: Box<[u32; 1024]>,
    overlapped: Box<OVERLAPPED>,
    asked: bool,
}

impl Request {
    fn new(folder: &Path, filter: u32) -> io::Result<Self> {
        let folder = File::options()
            .access_mode(FILE_LIST_DIRECTORY)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED)
            .open(folder)?;
        // SAFETY: zero is how the structure starts, as its documentation asks.
        let overlapped = Box::new(unsafe { zeroed::<OVERLAPPED>() });
        Ok(Self { folder, filter, event: event()?, buffer: Box::new([0; 1024]), overlapped, asked: false })
    }

    fn ask(&mut self) -> io::Result<()> {
        // SAFETY: the event is open.
        unsafe { ResetEvent(self.event.as_raw_handle()) };
        self.overlapped.hEvent = self.event.as_raw_handle();
        // SAFETY: the buffer is as long as said and aligned as asked; it and the structure live on
        // the heap until `take` or `drop` saw the request end.
        let asked = unsafe {
            ReadDirectoryChangesW(
                self.folder.as_raw_handle(),
                self.buffer.as_mut_ptr().cast(),
                size_of_val(&*self.buffer) as u32,
                0,
                self.filter,
                null_mut(),
                &mut *self.overlapped,
                None,
            )
        };
        if asked == 0 {
            return Err(io::Error::last_os_error());
        }
        self.asked = true;
        Ok(())
    }

    /// Takes the answer of a request whose event is set. What changed is not read: any change means
    /// "look again".
    fn take(&mut self) -> io::Result<()> {
        self.asked = false;
        let mut length = 0;
        // SAFETY: the handle and the structure are those of the request, still alive.
        let answered = unsafe { GetOverlappedResult(self.folder.as_raw_handle(), &*self.overlapped, &mut length, 1) };
        if answered == 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
    }
}

impl Drop for Request {
    fn drop(&mut self) {
        if !self.asked {
            return;
        }
        let mut length = 0;
        // SAFETY: the request is this thread's own; waiting for its end returns the buffer and the
        // structure before they are freed. Its answer, cancelled or not, is not needed.
        unsafe {
            CancelIoEx(self.folder.as_raw_handle(), &*self.overlapped);
            GetOverlappedResult(self.folder.as_raw_handle(), &*self.overlapped, &mut length, 1);
        }
    }
}
