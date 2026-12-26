//! The WebSocket upgrade every channel shares: the loopback credential, the client's name and the
//! protocol version. Each channel maps the failures to its own errors.

use tokio::net::TcpStream;
use tokio_tungstenite::WebSocketStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest as _;
use tokio_tungstenite::tungstenite::http::{HeaderName, HeaderValue};
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;

use trail_logging::{Area, LogValue, Logger};

use super::DaemonEndpoint;

static LOG: Logger = Logger::new(Area::Client, "socket");

pub type DaemonSocket = WebSocketStream<TcpStream>;

#[derive(Debug)]
pub enum SocketConnectFailure {
    /// The daemon answered the upgrade with this HTTP status.
    Status(u16),
    Transport(String),
}

/// Opens `path` on the daemon of `endpoint`, refusing messages above `maximum_message_bytes`. The
/// caller bounds it in time.
pub async fn connect_socket(
    endpoint: &DaemonEndpoint,
    path: &str,
    maximum_message_bytes: usize,
) -> Result<DaemonSocket, SocketConnectFailure> {
    let failed = |error: &dyn std::fmt::Display| SocketConnectFailure::Transport(error.to_string());
    let mut request =
        format!("ws://{}{path}", endpoint.canonical_host).into_client_request().map_err(|e| failed(&e))?;
    let protocol = ("X-Trail-Protocol-Version", endpoint.protocol_version.to_string());
    for (name, value) in endpoint.identity_headers().into_iter().chain([protocol]) {
        let name = HeaderName::from_bytes(name.as_bytes()).map_err(|e| failed(&e))?;
        let value = HeaderValue::from_str(&value).map_err(|e| failed(&e))?;
        request.headers_mut().insert(name, value);
    }
    let stream = TcpStream::connect(&endpoint.canonical_host).await.map_err(|e| failed(&e))?;
    if let Err(error) = stream.set_nodelay(true) {
        LOG.debug("TCP_NODELAY was not set.", &[("cause", LogValue::private(&error))]);
    }
    let config = WebSocketConfig::default()
        .max_message_size(Some(maximum_message_bytes))
        .max_frame_size(Some(maximum_message_bytes));
    match tokio_tungstenite::client_async_with_config(request, stream, Some(config)).await {
        Ok((socket, _)) => Ok(socket),
        Err(tokio_tungstenite::tungstenite::Error::Http(response)) => {
            Err(SocketConnectFailure::Status(response.status().as_u16()))
        }
        Err(error) => Err(failed(&error)),
    }
}
