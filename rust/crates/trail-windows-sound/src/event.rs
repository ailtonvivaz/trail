//! What wakes the thread that has a stream.
#![allow(unsafe_code)]

use std::io;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::time::Duration;

use trail_logging::{Area, LogValue, Logger};
use windows::Win32::Foundation::{HANDLE, WAIT_FAILED};
use windows::Win32::System::Threading::{CreateEventW, SetEvent, WaitForSingleObject};

static LOG: Logger = Logger::new(Area::Media, "sound-stream");

/// Set by the device when it took or has sound, and by whoever wants the thread to look again.
pub(crate) struct Event(OwnedHandle);

impl Event {
    pub(crate) fn new() -> io::Result<Self> {
        // SAFETY: a new event of this process, owned from here on.
        unsafe { Ok(Self(OwnedHandle::from_raw_handle(CreateEventW(None, false, false, None)?.0))) }
    }

    pub(crate) fn handle(&self) -> HANDLE {
        HANDLE(self.0.as_raw_handle())
    }

    pub(crate) fn set(&self) {
        // SAFETY: the event is open as long as this value.
        if let Err(error) = unsafe { SetEvent(self.handle()) } {
            LOG.debug("Could not wake a device's sound", &[("error", LogValue::error(&error))]);
        }
    }

    pub(crate) fn wait(&self, time: Duration) -> io::Result<()> {
        // SAFETY: as above.
        let answer = unsafe { WaitForSingleObject(self.handle(), time.as_millis() as u32) };
        if answer == WAIT_FAILED { Err(io::Error::last_os_error()) } else { Ok(()) }
    }
}
