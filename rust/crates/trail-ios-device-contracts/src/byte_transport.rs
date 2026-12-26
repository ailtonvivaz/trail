//! A raw duplex byte channel to one service of the phone, opened over the generation's tunnel.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::ThrowingEventStream;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceByteTransportFailure {
    /// The service is not offered by the phone (for example the developer disk image is not
    /// mounted).
    ServiceUnavailable(String),
    /// The write queue is full.
    Backpressure,
    Closed(String),
}

impl std::fmt::Display for IosDeviceByteTransportFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::ServiceUnavailable(message) | Self::Closed(message) => f.write_str(message),
            Self::Backpressure => f.write_str("The write queue is full."),
        }
    }
}

impl std::error::Error for IosDeviceByteTransportFailure {}

#[async_trait]
pub trait IosDeviceByteTransport: Send + Sync {
    /// Blocks of bytes as the phone sends them, at arbitrary boundaries. Finishes when the peer
    /// closes and fails when the link breaks. There is one consumer: the first call takes the stream,
    /// a later one gets `None`.
    fn incoming(&self) -> Option<ThrowingEventStream<Vec<u8>, IosDeviceByteTransportFailure>>;

    /// Queues bytes for the phone.
    async fn write(&self, data: &[u8]) -> Result<(), IosDeviceByteTransportFailure>;

    /// Closes the channel. Idempotent.
    async fn close(&self);
}

/// Opens the `remoteAXService` channel of a generation. A generation that can offers this trait
/// (`capability_of`).
#[async_trait]
pub trait IosDeviceRemoteAxOpening: Send + Sync {
    /// Opens within `timeout`; callers use the same remaining budget for the following handshake.
    async fn open_remote_ax(
        &self,
        timeout: Duration,
    ) -> Result<Arc<dyn IosDeviceByteTransport>, IosDeviceByteTransportFailure>;
}
