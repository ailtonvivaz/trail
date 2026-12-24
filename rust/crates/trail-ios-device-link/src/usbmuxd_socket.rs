use std::io::{ErrorKind, Read, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use crate::usbmuxd_client::LOG_USBMUXD;

/// The longest path a unix socket address holds, with its terminator.
const SOCKET_PATH_CAPACITY: usize = 104;

/// A blocking connection to usbmuxd's unix socket. `close()` is safe from any thread and unblocks a
/// read in progress, which is how a dropped `Listen` stream ends its reader thread.
pub(crate) struct UsbMuxdSocket {
    stream: UnixStream,
}

impl UsbMuxdSocket {
    pub fn connect(path: &str, receive_timeout: Option<Duration>) -> TrailResult<Self> {
        if path.len() >= SOCKET_PATH_CAPACITY {
            return Err(unavailable("The usbmuxd socket path is too long."));
        }
        let stream = UnixStream::connect(path).map_err(|error| {
            unavailable(format!("usbmuxd is not reachable (errno {}).", error.raw_os_error().unwrap_or(0)))
        })?;
        if let Err(error) = stream.set_read_timeout(receive_timeout) {
            LOG_USBMUXD.debug("usbmuxd receive timeout not set", &[("error", LogValue::error(&error))]);
        }
        Ok(Self { stream })
    }

    /// False when nobody listens at `path`: no socket, or one a finished usbmuxd left.
    pub fn is_served(path: &str) -> bool {
        !UnixStream::connect(path)
            .is_err_and(|error| matches!(error.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused))
    }

    pub fn send(&self, data: &[u8]) -> TrailResult<()> {
        (&self.stream).write_all(data).map_err(|_| unavailable("The usbmuxd connection closed while writing."))
    }

    pub fn receive(&self, count: usize) -> TrailResult<Vec<u8>> {
        let mut data = vec![0; count];
        let mut offset = 0;
        while offset < count {
            match (&self.stream).read(&mut data[offset..]) {
                Ok(0) => return Err(unavailable("usbmuxd closed the connection.")),
                Ok(read) => offset += read,
                Err(error) if error.kind() == ErrorKind::Interrupted => {}
                Err(error) => {
                    let errno = error.raw_os_error().unwrap_or(0);
                    return Err(unavailable(format!("Reading from usbmuxd failed (errno {errno}).")));
                }
            }
        }
        Ok(data)
    }

    pub fn close(&self) {
        if let Err(error) = self.stream.shutdown(Shutdown::Both) {
            // The peer closed first, or this is the second close.
            LOG_USBMUXD.debug("usbmuxd socket shutdown", &[("error", LogValue::error(&error))]);
        }
    }
}

fn unavailable(message: impl Into<String>) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message)
}
