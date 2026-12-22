//! A kernel event queue for process exits, forks and folder writes. The queue is itself a
//! descriptor that becomes readable when it holds events.

use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};

use tokio::io::Interest;
use tokio::io::unix::AsyncFd;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KernelEvent {
    Process { pid: i32, exited: bool, forked: bool },
    DirectoryWritten,
}

pub struct KernelQueue(OwnedFd);

impl AsRawFd for KernelQueue {
    fn as_raw_fd(&self) -> RawFd {
        self.0.as_raw_fd()
    }
}

fn change(ident: usize, filter: i16, flags: u16, fflags: u32) -> libc::kevent {
    libc::kevent { ident, filter, flags, fflags, data: 0, udata: std::ptr::null_mut() }
}

impl KernelQueue {
    /// The queue as something the runtime waits on until it holds events.
    pub fn into_async(self) -> io::Result<AsyncFd<Self>> {
        // SAFETY: the queue owns its descriptor, which stays open and the same while the
        // registration holds the queue.
        unsafe { AsyncFd::register_with_interest(self, Interest::READABLE) }.map_err(io::Error::from)
    }

    pub fn new() -> io::Result<Self> {
        // SAFETY: `kqueue` takes nothing and returns a new descriptor or -1.
        let descriptor = unsafe { libc::kqueue() };
        if descriptor < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the descriptor was just created and nothing else owns it.
        Ok(Self(unsafe { OwnedFd::from_raw_fd(descriptor) }))
    }

    fn apply(&self, change: &libc::kevent) -> io::Result<()> {
        // SAFETY: one change is read from a live value and no event is written.
        let status = unsafe { libc::kevent(self.0.as_raw_fd(), change, 1, std::ptr::null_mut(), 0, std::ptr::null()) };
        if status < 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
    }

    /// Reports the exit of `pid`, and its forks when asked. Fails when there is no such process.
    pub fn watch_process(&self, pid: i32, forks: bool) -> io::Result<()> {
        let ident = usize::try_from(pid).map_err(io::Error::other)?;
        let notes = if forks { libc::NOTE_EXIT | libc::NOTE_FORK } else { libc::NOTE_EXIT };
        self.apply(&change(ident, libc::EVFILT_PROC, libc::EV_ADD | libc::EV_CLEAR, notes))
    }

    pub fn unwatch_process(&self, pid: i32) {
        let Ok(ident) = usize::try_from(pid) else { return };
        // The kernel drops the watch of a process that exited, so this usually finds nothing.
        if let Err(error) = self.apply(&change(ident, libc::EVFILT_PROC, libc::EV_DELETE, 0))
            && error.raw_os_error() != Some(libc::ENOENT)
            && error.raw_os_error() != Some(libc::ESRCH)
        {
            trail_ios_toolchain::LOG
                .debug("Could not stop watching a process", &[("cause", trail_logging::LogValue::error(&error))]);
        }
    }

    /// Reports writes to the folder for as long as `folder` stays open.
    pub fn watch_directory(&self, folder: &File) -> io::Result<()> {
        let ident = usize::try_from(folder.as_raw_fd()).map_err(io::Error::other)?;
        self.apply(&change(ident, libc::EVFILT_VNODE, libc::EV_ADD | libc::EV_CLEAR, libc::NOTE_WRITE))
    }

    /// The events pending now, without waiting.
    pub fn events(&self) -> io::Result<Vec<KernelEvent>> {
        let mut events = Vec::new();
        let now = libc::timespec { tv_sec: 0, tv_nsec: 0 };
        loop {
            let mut buffer = [change(0, 0, 0, 0); 16];
            // SAFETY: the kernel writes at most the 16 events the buffer holds; no change is read.
            let count = unsafe { libc::kevent(self.0.as_raw_fd(), std::ptr::null(), 0, buffer.as_mut_ptr(), 16, &now) };
            let count = usize::try_from(count).map_err(|_| io::Error::last_os_error())?;
            for event in &buffer[..count] {
                if event.filter == libc::EVFILT_VNODE {
                    events.push(KernelEvent::DirectoryWritten);
                } else if event.filter == libc::EVFILT_PROC
                    && let Ok(pid) = i32::try_from(event.ident)
                {
                    events.push(KernelEvent::Process {
                        pid,
                        exited: event.fflags & libc::NOTE_EXIT != 0,
                        forked: event.fflags & libc::NOTE_FORK != 0,
                    });
                }
            }
            if count < buffer.len() {
                return Ok(events);
            }
        }
    }
}
