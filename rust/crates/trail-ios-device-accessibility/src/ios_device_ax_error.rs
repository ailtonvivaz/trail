//! What a read of the phone's accessibility tree can fail with.

use thiserror::Error;
use trail_base::TrailError;
use trail_ios_device_contracts::IosDeviceByteTransportFailure;

use crate::remote_ax_client::RemoteAxError;

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum IosDeviceAxReadError {
    #[error("no application object for process {pid}")]
    NoApplicationObject { pid: i64 },
}

#[derive(Debug, Clone, PartialEq, Error)]
pub enum IosDeviceAxError {
    #[error(transparent)]
    Remote(#[from] RemoteAxError),
    #[error(transparent)]
    Transport(#[from] IosDeviceByteTransportFailure),
    #[error(transparent)]
    Read(#[from] IosDeviceAxReadError),
    #[error(transparent)]
    Trail(#[from] TrailError),
}
