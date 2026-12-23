//! A channel about a device another process drives. The first message names the device; from there
//! on both sides' messages pass through unchanged and in order, and an end on one side ends the
//! other. Nothing is queued here: a client that reads slowly slows the driving process, whose own
//! mailbox then drops frames as it does for any slow client.

use async_trait::async_trait;
use futures_util::stream::{SplitSink, SplitStream};
use futures_util::{SinkExt as _, StreamExt as _};
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::watch;
use tokio_tungstenite::tungstenite::Message;
use trail_api::ClientKind;
use trail_base::{TrailError, TrailResult};
use trail_client::wire::DaemonSocket;
use trail_logging::{LogValue, Logger};

use super::daemon_web_socket::{DaemonWebSocket, NORMAL_CLOSURE, WebSocketMessage, WebSocketReader, WebSocketWriter};
use super::http_daemon_host_transport::{DaemonWebSocketChannel, until_stopping};

/// The close a client gets when the driving process ends without one.
const INTERNAL_ERROR: u16 = 1011;

/// Opens channels in the process that drives a device.
#[async_trait]
pub trait ForeignChannels: Send + Sync {
    /// The canonical id of the device `selector` names, when another process drives it.
    async fn device(&self, selector: &str) -> Option<String>;

    async fn open(&self, path: &str, client_name: Option<&str>) -> TrailResult<DaemonSocket>;
}

/// Who serves a channel.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum ChannelOwner {
    /// This process; its handler still reads every message from the first.
    Own,
    /// Another process, which has finished: the socket is to be closed with this code.
    Foreign(u16),
}

/// What the first message says.
struct Opening {
    message: Value,
    device: String,
    request_id: String,
}

impl Opening {
    fn read(text: &str) -> Option<Self> {
        let message: Value = serde_json::from_str(text).ok()?;
        let device = message.get("deviceId")?.as_str()?.to_owned();
        let request_id = message.get("requestId")?.as_str()?.to_owned();
        Some(Self { message, device, request_id })
    }

    /// The message with the device under the id the other process knows it by. A client that came
    /// through Trail Remote's listener is named here: the other process only sees loopback.
    fn addressed_to(mut self, device: &str, through_remote: bool) -> String {
        self.message["deviceId"] = Value::from(device);
        if through_remote && let Some(kind) = self.message.get_mut("clientKind") {
            *kind = Value::from(ClientKind::Remote.as_str());
        }
        self.message.to_string()
    }
}

/// Serves the channel to its end when its device is another process's. What this process refuses
/// (a message that is not an opening, a selector that chooses nothing) stays with its handler.
pub(super) async fn serve_foreign_channel<S>(
    socket: &mut DaemonWebSocket<S>,
    channel: DaemonWebSocketChannel,
    channels: &dyn ForeignChannels,
    client_name: Option<&str>,
    through_remote: bool,
    stopping: &mut watch::Receiver<bool>,
    logger: Logger,
) -> ChannelOwner
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let mut stop = stopping.clone();
    let opened = async {
        let opening = Opening::read(socket.reader.peek_text().await?)?;
        let device = channels.device(&opening.device).await?;
        Some((opening, device))
    };
    let (opening, device) = tokio::select! {
        opened = opened => match opened {
            Some(opened) => opened,
            None => return ChannelOwner::Own,
        },
        () = until_stopping(&mut stop) => return ChannelOwner::Own,
    };
    let failed = |error: &TrailError| {
        logger.debug(
            "A channel of a device another process drives did not open",
            &[("channel", LogValue::public(channel.as_str())), ("error.code", LogValue::public(error.code))],
        );
        refusal(channel, error, &opening.request_id)
    };
    let foreign = tokio::select! {
        foreign = channels.open(channel.path(), client_name) => foreign,
        () = until_stopping(&mut stop) => return ChannelOwner::Own,
    };
    let foreign = match foreign {
        Ok(foreign) => foreign,
        Err(error) => {
            if let Err(error) = socket.writer.send_text(&failed(&error)).await {
                logger.debug("The client left first", &[("error.type", LogValue::public(error.type_name()))]);
            }
            return ChannelOwner::Foreign(NORMAL_CLOSURE);
        }
    };
    let (mut outgoing, mut incoming) = foreign.split();
    socket.reader.replace_peeked(WebSocketMessage::Text(opening.addressed_to(&device, through_remote)));
    let code = tokio::select! {
        () = to_process(&mut socket.reader, &mut outgoing, logger) => NORMAL_CLOSURE,
        code = to_client(&mut incoming, &socket.writer, logger) => code,
        () = until_stopping(&mut stop) => NORMAL_CLOSURE,
    };
    // The process ends what it opened on a close; one that is gone has nothing left to end.
    if let Err(error) = outgoing.close().await {
        logger.debug("The process had already closed", &[("cause", LogValue::private(&error))]);
    }
    ChannelOwner::Foreign(code)
}

async fn to_process<S>(reader: &mut WebSocketReader<S>, outgoing: &mut SplitSink<DaemonSocket, Message>, logger: Logger)
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    loop {
        let message = match reader.next_message().await {
            Ok(Some(WebSocketMessage::Text(text))) => Message::text(text),
            Ok(Some(WebSocketMessage::Binary(data))) => Message::binary(data),
            Ok(None) => return,
            Err(error) => {
                logger.debug("A relayed client failed", &[("error.type", LogValue::public(error.type_name()))]);
                return;
            }
        };
        if let Err(error) = outgoing.send(message).await {
            logger.debug("The driving process stopped reading", &[("cause", LogValue::private(&error))]);
            // Its last words, if any, are still to be read.
            return std::future::pending().await;
        }
    }
}

/// The code to close the client with.
async fn to_client(incoming: &mut SplitStream<DaemonSocket>, writer: &WebSocketWriter, logger: Logger) -> u16 {
    loop {
        let sent = match incoming.next().await {
            Some(Ok(Message::Text(text))) => writer.send_text(&text).await,
            Some(Ok(Message::Binary(data))) => writer.send_binary(vec![data]).await,
            Some(Ok(Message::Close(frame))) => return frame.map_or(NORMAL_CLOSURE, |frame| frame.code.into()),
            Some(Ok(_)) => continue,
            Some(Err(error)) => {
                logger.debug("The driving process left", &[("cause", LogValue::private(&error))]);
                return INTERNAL_ERROR;
            }
            None => return INTERNAL_ERROR,
        };
        if let Err(error) = sent {
            logger.debug("A relayed client left", &[("error.type", LogValue::public(error.type_name()))]);
            return NORMAL_CLOSURE;
        }
    }
}

/// `error` as the channel's own terminal message.
fn refusal(channel: DaemonWebSocketChannel, error: &TrailError, request_id: &str) -> String {
    let model = trail_wire::error_model(error, request_id);
    let mut event = json!({
        "version": trail_wire::protocol_version(trail_api::ProtocolVersion::CURRENT),
        "sequence": 1,
        "correlationId": request_id,
    });
    let (kind, fields) = match channel {
        DaemonWebSocketChannel::ScreenStreams => (
            "stream.error",
            json!({
                "errorCode": model.code, "errorMessage": model.message,
                "retryable": model.retryable,
                "errorDetails": (!model.details.is_empty()).then_some(model.details),
            }),
        ),
        DaemonWebSocketChannel::NetworkEvents => (
            "network.events.error",
            json!({
                "error": { "code": model.code, "message": model.message, "retryable": model.retryable },
            }),
        ),
        DaemonWebSocketChannel::LogFollows => ("logs.error", json!({ "error": model })),
        DaemonWebSocketChannel::SessionHolds | DaemonWebSocketChannel::Observations => {
            ("error", json!({ "error": model }))
        }
    };
    event["type"] = Value::from(kind);
    if let (Some(event), Value::Object(fields)) = (event.as_object_mut(), fields) {
        event.extend(fields.into_iter().filter(|(_, value)| !value.is_null()));
    }
    event.to_string()
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use tokio::io::DuplexStream;
    use tokio::net::{TcpListener, TcpStream};
    use tokio::task::JoinHandle;
    use tokio_tungstenite::WebSocketStream;
    use tokio_tungstenite::tungstenite::protocol::frame::CloseFrame;
    use tokio_tungstenite::tungstenite::protocol::{Role, WebSocketConfig};
    use trail_base::TrailErrorCode;
    use trail_logging::Area;

    use super::*;

    const LIMIT: usize = 1 << 20;

    /// Drives `ios-simulator:A`, which it also calls "iPhone"; its channels open on `process`.
    struct Channels {
        process: Option<String>,
    }

    #[async_trait]
    impl ForeignChannels for Channels {
        async fn device(&self, selector: &str) -> Option<String> {
            ["iPhone", "ios-simulator:A"].contains(&selector).then(|| "ios-simulator:A".to_owned())
        }

        async fn open(&self, path: &str, client_name: Option<&str>) -> TrailResult<DaemonSocket> {
            assert_eq!((path, client_name), ("/v0/screen-streams", Some("Example")));
            let Some(process) = &self.process else {
                return Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "Gone.").retryable(true));
            };
            let stream = TcpStream::connect(process).await.unwrap();
            Ok(tokio_tungstenite::client_async(format!("ws://{process}/"), stream).await.unwrap().0)
        }
    }

    type Client = WebSocketStream<DuplexStream>;
    type Served = JoinHandle<(ChannelOwner, DaemonWebSocket<DuplexStream>)>;

    async fn client() -> (Client, DaemonWebSocket<DuplexStream>) {
        let (client, server) = tokio::io::duplex(1 << 16);
        let client = WebSocketStream::from_raw_socket(client, Role::Client, None::<WebSocketConfig>).await;
        (client, DaemonWebSocket::new(server, LIMIT))
    }

    fn serve(
        mut socket: DaemonWebSocket<DuplexStream>,
        process: Option<String>,
        stop: watch::Receiver<bool>,
    ) -> Served {
        tokio::spawn(async move {
            let (channel, mut stop) = (DaemonWebSocketChannel::ScreenStreams, stop);
            let (channels, logger) = (Channels { process }, Logger::new(Area::Daemon, "test"));
            let owner =
                serve_foreign_channel(&mut socket, channel, &channels, Some("Example"), false, &mut stop, logger).await;
            (owner, socket)
        })
    }

    async fn soon<T>(work: impl Future<Output = T>) -> T {
        tokio::time::timeout(Duration::from_secs(10), work).await.expect("it never came")
    }

    /// A client and the process at the ends of one relayed channel, its opening delivered.
    async fn relayed(stop: watch::Receiver<bool>) -> (Client, WebSocketStream<TcpStream>, Served) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap().to_string();
        let (mut client, socket) = client().await;
        let served = serve(socket, Some(address), stop);
        let opening = json!({ "type": "stream.open", "requestId": "r1", "deviceId": "iPhone", "fps": 60 });
        client.send(Message::text(opening.to_string())).await.unwrap();
        let mut process = tokio_tungstenite::accept_async(listener.accept().await.unwrap().0).await.unwrap();
        let first = soon(process.next()).await.unwrap().unwrap().into_text().unwrap();
        let first: Value = serde_json::from_str(&first).unwrap();
        let named = json!({ "type": "stream.open", "requestId": "r1", "deviceId": "ios-simulator:A", "fps": 60 });
        assert_eq!(first, named);
        (client, process, served)
    }

    #[tokio::test]
    async fn both_sides_messages_pass_in_order_and_the_process_close_reaches_the_client() {
        let (_stop, stopping) = watch::channel(false);
        let (mut client, mut process, served) = relayed(stopping).await;
        let from_process = [Message::text("opened"), Message::binary(vec![7; 100_000]), Message::text("after")];
        let from_client = [Message::text("ping"), Message::binary(vec![1, 2])];
        for message in &from_process {
            process.send(message.clone()).await.unwrap();
        }
        for message in &from_client {
            client.send(message.clone()).await.unwrap();
        }
        for message in from_process {
            assert_eq!(soon(client.next()).await.unwrap().unwrap(), message);
        }
        for message in from_client {
            assert_eq!(soon(process.next()).await.unwrap().unwrap(), message);
        }
        process.close(Some(CloseFrame { code: 4001.into(), reason: "".into() })).await.unwrap();
        assert_eq!(soon(served).await.unwrap().0, ChannelOwner::Foreign(4001));
    }

    #[tokio::test]
    async fn a_client_that_leaves_and_a_daemon_that_stops_close_the_process_side() {
        let (_stop, stopping) = watch::channel(false);
        let (mut client, mut process, served) = relayed(stopping).await;
        client.close(None).await.unwrap();
        assert!(matches!(soon(process.next()).await, Some(Ok(Message::Close(_)))));
        assert_eq!(soon(served).await.unwrap().0, ChannelOwner::Foreign(NORMAL_CLOSURE));

        let (stop, stopping) = watch::channel(false);
        let (_client, mut process, served) = relayed(stopping).await;
        stop.send(true).unwrap();
        assert!(matches!(soon(process.next()).await, Some(Ok(Message::Close(_)))));
        soon(served).await.unwrap();
    }

    #[tokio::test]
    async fn a_process_that_dies_is_not_a_normal_end() {
        let (_stop, stopping) = watch::channel(false);
        let (_client, process, served) = relayed(stopping).await;
        drop(process);
        assert_eq!(soon(served).await.unwrap().0, ChannelOwner::Foreign(INTERNAL_ERROR));
    }

    #[tokio::test]
    async fn a_channel_that_does_not_open_says_so_in_its_own_words() {
        let (_stop, stopping) = watch::channel(false);
        let (mut client, socket) = client().await;
        let served = serve(socket, None, stopping);
        client.send(Message::text(r#"{"requestId":"r1","deviceId":"iPhone"}"#)).await.unwrap();
        let said = soon(client.next()).await.unwrap().unwrap().into_text().unwrap();
        let said: Value = serde_json::from_str(&said).unwrap();
        let expected = json!({
            "version": { "major": 0, "minor": 6 }, "sequence": 1, "type": "stream.error", "correlationId": "r1",
            "errorCode": "host_transport_unavailable", "errorMessage": "Gone.", "retryable": true,
        });
        assert_eq!(said, expected);
        assert_eq!(soon(served).await.unwrap().0, ChannelOwner::Foreign(NORMAL_CLOSURE));
    }

    #[tokio::test]
    async fn what_this_process_serves_or_refuses_is_left_unread() {
        let messages = [
            Message::text(r#"{"requestId":"r1","deviceId":"android-emulator:P"}"#),
            Message::text(r#"{"deviceId":"iPhone"}"#),
            Message::text("not json"),
            Message::binary(vec![1]),
        ];
        for message in messages {
            let (_stop, stopping) = watch::channel(false);
            let (mut client, socket) = client().await;
            let served = serve(socket, None, stopping);
            client.send(message.clone()).await.unwrap();
            let (owner, mut socket) = soon(served).await.unwrap();
            assert_eq!(owner, ChannelOwner::Own);
            let left = match socket.reader.next_message().await.unwrap().unwrap() {
                WebSocketMessage::Text(text) => Message::text(text),
                WebSocketMessage::Binary(data) => Message::binary(data),
            };
            assert_eq!(left, message);
        }
    }
}
