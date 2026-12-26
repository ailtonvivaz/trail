//! One `/v0/session-holds` socket: each message of the client is answered before the next is read.

use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::watch;
use trail_logging::{LogValue, Logger};

use super::daemon_web_socket::{DaemonWebSocket, WebSocketError, WebSocketMessage};
use super::http_daemon_host_transport::until_stopping;
use crate::wire::DaemonSessionHoldWireSession;

enum Ending {
    /// The protocol said its last word.
    Finished,
    ClientLeft,
    /// The listener is stopping.
    Stopped,
    SocketFailed(WebSocketError),
    /// The protocol could not answer a message.
    AnswerFailed,
}

/// Serves the hold until it ends, the client leaves or the listener stops, and leaves no Session
/// behind. The socket is still to be closed.
pub(super) async fn serve_session_hold<S>(
    socket: &mut DaemonWebSocket<S>,
    wire: &DaemonSessionHoldWireSession,
    connection_id: &str,
    stopping: &mut watch::Receiver<bool>,
    logger: Logger,
) where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let connection = || ("connection", LogValue::id(connection_id));
    match answer_messages(socket, wire, stopping).await {
        Ending::Finished => {}
        Ending::ClientLeft => {
            wire.disconnect().await;
        }
        Ending::Stopped => {
            wire.cancel().await;
            logger.debug("WebSocket Session hold handler was cancelled", &[connection()]);
        }
        Ending::SocketFailed(error) => {
            wire.disconnect().await;
            logger.debug(
                "WebSocket Session hold transport ended with an error",
                &[connection(), ("error.type", LogValue::public(error.type_name()))],
            );
        }
        Ending::AnswerFailed => {
            wire.disconnect().await;
            logger.debug(
                "WebSocket Session hold transport ended with an error",
                &[connection(), ("error.type", LogValue::public("TrailError"))],
            );
        }
    }
}

async fn answer_messages<S>(
    socket: &mut DaemonWebSocket<S>,
    wire: &DaemonSessionHoldWireSession,
    stopping: &mut watch::Receiver<bool>,
) -> Ending
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    loop {
        let message = tokio::select! {
            message = socket.reader.next_message() => message,
            () = until_stopping(stopping) => return Ending::Stopped,
        };
        let answered = match message {
            Ok(None) => return Ending::ClientLeft,
            Err(error) => return Ending::SocketFailed(error),
            Ok(Some(WebSocketMessage::Text(text))) => {
                let answering = wire.receive_text(&text);
                tokio::pin!(answering);
                tokio::select! {
                    answered = &mut answering => answered,
                    () = until_stopping(stopping) => {
                        // An acquire under way runs to its end, which now closes what it opened;
                        // its answer is not written.
                        wire.cancel().await;
                        drop(answering.await);
                        return Ending::Stopped;
                    }
                }
            }
            Ok(Some(WebSocketMessage::Binary(_))) => wire.receive_binary().await,
        };
        let response = match answered {
            Ok(Some(response)) => response,
            Ok(None) => return Ending::Finished,
            Err(_) => return Ending::AnswerFailed,
        };
        if let Err(error) = socket.writer.send_text(&response.text).await {
            return Ending::SocketFailed(error);
        }
        if response.terminal {
            return Ending::Finished;
        }
    }
}
