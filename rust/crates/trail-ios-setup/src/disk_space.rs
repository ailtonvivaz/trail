//! Free space where simulator runtimes are installed.

use trail_device::HostDiskSpace;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::native;

/// Behind a trait so tests set the number.
pub trait HostDiskSpaceReading: Send + Sync {
    fn read(&self) -> Option<HostDiskSpace>;
}

/// The free space of the system volume as Finder and Storage settings show it, which counts
/// purgeable space as available.
#[derive(Debug, Clone)]
pub struct SystemHostDiskSpaceReader {
    path: String,
}

impl SystemHostDiskSpaceReader {
    pub fn new(path: impl Into<String>) -> Self {
        Self { path: path.into() }
    }
}

impl Default for SystemHostDiskSpaceReader {
    fn default() -> Self {
        Self::new("/")
    }
}

impl HostDiskSpaceReading for SystemHostDiskSpaceReader {
    fn read(&self) -> Option<HostDiskSpace> {
        match native::volume_free_bytes(&self.path) {
            Ok(Some(free_bytes)) => Some(HostDiskSpace { free_bytes, volume: self.path.clone() }),
            Ok(None) => {
                LOG.debug("Free disk space is not reported for the system volume.", &[]);
                None
            }
            Err(error) => {
                LOG.debug("Could not read free disk space", &[("error", LogValue::error(&*error))]);
                None
            }
        }
    }
}
