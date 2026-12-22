//! The TCP socket to the forwarded Runner port.

use std::sync::Arc;

use async_trait::async_trait;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::sync::Mutex;

use crate::transport::AndroidRunnerTransportError;

#[async_trait]
pub trait AndroidRunnerSocket: Send + Sync {
    /// At most `maximum_bytes`. An empty value means end of stream.
    async fn read(&self, maximum_bytes: usize) -> Result<Vec<u8>, AndroidRunnerTransportError>;
    async fn write(&self, data: &[u8]) -> Result<(), AndroidRunnerTransportError>;
    async fn close(&self) -> Result<(), AndroidRunnerTransportError>;
}

#[async_trait]
pub trait AndroidRunnerSocketConnecting: Send + Sync {
    async fn connect(
        &self,
        host: &str,
        port: u16,
    ) -> Result<Arc<dyn AndroidRunnerSocket>, AndroidRunnerTransportError>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct TcpAndroidRunnerSocketConnector;

#[async_trait]
impl AndroidRunnerSocketConnecting for TcpAndroidRunnerSocketConnector {
    async fn connect(
        &self,
        host: &str,
        port: u16,
    ) -> Result<Arc<dyn AndroidRunnerSocket>, AndroidRunnerTransportError> {
        if host.is_empty() {
            return Err(AndroidRunnerTransportError::InvalidConfiguration { field: "host" });
        }
        if port == 0 {
            return Err(AndroidRunnerTransportError::InvalidConfiguration { field: "port" });
        }
        let failed = |_| AndroidRunnerTransportError::ConnectionFailed;
        let stream = TcpStream::connect((host, port)).await.map_err(failed)?;
        stream.set_nodelay(true).map_err(failed)?;
        let (reader, writer) = stream.into_split();
        Ok(Arc::new(TcpRunnerSocket { reader: Mutex::new(Some(reader)), writer: Mutex::new(Some(writer)) }))
    }
}

struct TcpRunnerSocket {
    reader: Mutex<Option<OwnedReadHalf>>,
    writer: Mutex<Option<OwnedWriteHalf>>,
}

#[async_trait]
impl AndroidRunnerSocket for TcpRunnerSocket {
    async fn read(&self, maximum_bytes: usize) -> Result<Vec<u8>, AndroidRunnerTransportError> {
        if maximum_bytes == 0 {
            return Err(AndroidRunnerTransportError::InvalidConfiguration { field: "maximumBytes" });
        }
        let mut reader = self.reader.lock().await;
        let Some(reader) = reader.as_mut() else { return Ok(Vec::new()) };
        let mut buffer = vec![0; maximum_bytes];
        let count =
            reader.read(&mut buffer).await.map_err(|_| AndroidRunnerTransportError::ConnectionClosed)?;
        buffer.truncate(count);
        Ok(buffer)
    }

    async fn write(&self, data: &[u8]) -> Result<(), AndroidRunnerTransportError> {
        let mut writer = self.writer.lock().await;
        let writer = writer.as_mut().ok_or(AndroidRunnerTransportError::ConnectionClosed)?;
        writer.write_all(data).await.map_err(|_| AndroidRunnerTransportError::ConnectionClosed)
    }

    /// The reader of this socket must have stopped: its half is dropped here.
    async fn close(&self) -> Result<(), AndroidRunnerTransportError> {
        if let Some(mut writer) = self.writer.lock().await.take() {
            match writer.shutdown().await {
                Ok(()) => {}
                // The Runner closes its side after acknowledging a graceful shutdown; a remote close
                // racing this one already proves the channel is absent.
                Err(error) if error.kind() == std::io::ErrorKind::NotConnected => {}
                Err(_) => return Err(AndroidRunnerTransportError::ConnectionClosed),
            }
        }
        self.reader.lock().await.take();
        Ok(())
    }
}
