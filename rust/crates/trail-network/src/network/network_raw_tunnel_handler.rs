//! The relay used after an HTTP protocol upgrade: one write at a time in each direction, so
//! memory stays bounded by the sockets' buffers, and either side ending closes both.

use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use trail_logging::{LogValue, Logger};

pub(crate) async fn relay_raw_tunnel<A, B>(downstream: A, upstream: B, log: &Logger)
where
    A: AsyncRead + AsyncWrite,
    B: AsyncRead + AsyncWrite,
{
    let (mut downstream_read, mut downstream_write) = tokio::io::split(downstream);
    let (mut upstream_read, mut upstream_write) = tokio::io::split(upstream);
    let relayed = tokio::select! {
        result = tokio::io::copy(&mut downstream_read, &mut upstream_write) => result,
        result = tokio::io::copy(&mut upstream_read, &mut downstream_write) => result,
    };
    if let Err(error) = relayed {
        log.debug("Raw network proxy tunnel closed after relay failure", &[("error", LogValue::error(&error))]);
    }
    for closed in [upstream_write.shutdown().await, downstream_write.shutdown().await] {
        if let Err(error) = closed {
            // The other side closed first; there is nothing left to flush.
            log.debug("Raw network proxy tunnel side was already closed", &[("error", LogValue::error(&error))]);
        }
    }
}
