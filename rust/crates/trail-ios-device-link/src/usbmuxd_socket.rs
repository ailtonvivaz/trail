use std::io::{ErrorKind, Read, Write};
use std::net::Shutdown;
#[cfg(windows)]
use std::net::TcpStream as Stream;
#[cfg(unix)]
use std::os::unix::net::UnixStream as Stream;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use crate::usbmuxd_client::LOG_USBMUXD;

/// The longest path a unix socket address holds, with its terminator.
#[cfg(unix)]
const SOCKET_PATH_CAPACITY: usize = 104;

/// How long a service on this computer has to take a connection. Windows itself keeps trying a port
/// nobody listens on for two seconds.
#[cfg(windows)]
const LOCAL_CONNECT_TIMEOUT: Duration = Duration::from_millis(300);

#[cfg(unix)]
fn open(path: &str) -> std::io::Result<Stream> {
    Stream::connect(path)
}

/// `address` is `ip:port`: Apple's service for Windows listens on the loopback, not on a socket file.
#[cfg(windows)]
fn open(address: &str) -> std::io::Result<Stream> {
    let address = address.parse().map_err(|error| std::io::Error::new(ErrorKind::InvalidInput, error))?;
    let stream = Stream::connect_timeout(&address, LOCAL_CONNECT_TIMEOUT)?;
    stream.set_nodelay(true)?;
    Ok(stream)
}

/// A blocking connection to usbmuxd. `close()` is safe from any thread and unblocks a
/// read in progress, which is how a dropped `Listen` stream ends its reader thread.
pub(crate) struct UsbMuxdSocket {
    stream: Stream,
}

impl UsbMuxdSocket {
    pub fn connect(path: &str, receive_timeout: Option<Duration>) -> TrailResult<Self> {
        #[cfg(unix)]
        if path.len() >= SOCKET_PATH_CAPACITY {
            return Err(unavailable("The usbmuxd socket path is too long."));
        }
        let stream = open(path).map_err(|error| {
            unavailable(format!("usbmuxd is not reachable (errno {}).", error.raw_os_error().unwrap_or(0)))
        })?;
        if let Err(error) = stream.set_read_timeout(receive_timeout) {
            LOG_USBMUXD.debug("usbmuxd receive timeout not set", &[("error", LogValue::error(&error))]);
        }
        Ok(Self { stream })
    }

    /// False when nobody listens at `path`: no socket, or one a finished usbmuxd left.
    pub fn is_served(path: &str) -> bool {
        !open(path).is_err_and(|error| {
            let nobody = matches!(error.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused);
            nobody || (cfg!(windows) && error.kind() == ErrorKind::TimedOut)
        })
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
