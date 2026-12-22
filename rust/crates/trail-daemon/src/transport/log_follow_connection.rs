//! One `/v0/log-follows` socket: the client's messages answered one at a time, beside the one
//! writer of everything the follow sends.

use std::sync::atomic::{AtomicBool, Ordering};

use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::watch;
use trail_base::TrailError;
use trail_logging::{LogValue, Logger};

use super::daemon_web_socket::{
    DaemonWebSocket, NORMAL_CLOSURE, WebSocketError, WebSocketMessage, WebSocketReader, WebSocketWriter,
};
use super::http_daemon_host_transport::until_stopping;
use crate::wire::{DaemonLogFollowOutbound, DaemonLogFollowWireSession};

const UNEXPECTED_SERVER_ERROR: u16 = 1011;

/// Why one side of the connection gave up.
enum LogFollowFailure {
    Socket(WebSocketError),
    /// The follow's output ended with an error: even its last event found no room.
    Output(TrailError),
}

impl LogFollowFailure {
    fn type_name(&self) -> &'static str {
        match self {
            Self::Socket(error) => error.type_name(),
            Self::Output(_) => "TrailError",
        }
    }

    /// A message the protocol refuses closes with its own code, anything else with `1011`.
    fn close_code(&self) -> u16 {
        match self {
            Self::Socket(WebSocketError::Message(code)) => *code,
            _ => UNEXPECTED_SERVER_ERROR,
        }
    }
}

/// Which side ended first.
enum First {
    Reader(Result<(), LogFollowFailure>),
    Writer(Result<(), LogFollowFailure>),
}

/// Serves the follow until it ends, the client leaves or the listener stops, and leaves no
/// Session behind. Answers the close the socket still needs, or `None` once the listener stops and
/// nothing more goes out.
pub(super) async fn serve_log_follow<S>(
    socket: &mut DaemonWebSocket<S>,
    wire: &DaemonLogFollowWireSession,
    outbound: DaemonLogFollowOutbound,
    connection_id: &str,
    stopping: &mut watch::Receiver<bool>,
    logger: Logger,
) -> Option<u16>
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let ended = AtomicBool::new(false);
    let answering = AtomicBool::new(false);
    let writer = socket.writer.clone();
    let mut reading = Box::pin(read_messages(&mut socket.reader, wire, &ended, &answering));
    let mut writing = Box::pin(write_responses(&writer, outbound));
    let first = tokio::select! {
        () = until_stopping(stopping) => None,
        read = &mut reading => Some(First::Reader(read)),
        written = &mut writing => Some(First::Writer(written)),
    };
    ended.store(true, Ordering::SeqCst);
    // Whatever the follow still sends from here on has no writer.
    drop(writing);
    let connection = || ("connection", LogValue::id(connection_id));
    let outcome = match first {
        None => {
            // A message being answered runs to its end; an open under way then closes what it
            // opened.
            wire.cancel().await;
            if answering.load(Ordering::SeqCst) {
                drop(reading.await);
            }
            logger.debug("Log follow WebSocket handler was cancelled", &[connection()]);
            return None;
        }
        Some(First::Reader(read)) => read,
        Some(First::Writer(written)) => {
            let mut outcome = written;
            if answering.load(Ordering::SeqCst) {
                let read = reading.await;
                if outcome.is_ok() {
                    outcome = read;
                }
            }
            outcome
        }
    };
    wire.disconnect().await;
    match outcome {
        Ok(()) => Some(NORMAL_CLOSURE),
        Err(failure) => {
            logger.debug(
                "Log follow WebSocket transport ended with an error",
                &[connection(), ("error.type", LogValue::public(failure.type_name()))],
            );
            Some(failure.close_code())
        }
    }
}

/// Hands each message to the protocol, waiting for its answer before reading the next. The client
/// leaving disconnects the follow.
async fn read_messages<S>(
    reader: &mut WebSocketReader<S>,
    wire: &DaemonLogFollowWireSession,
    ended: &AtomicBool,
    answering: &AtomicBool,
) -> Result<(), LogFollowFailure>
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    loop {
        let message = match reader.next_message().await {
            Ok(Some(message)) => message,
            Ok(None) => break,
            Err(error) => return Err(LogFollowFailure::Socket(error)),
        };
        answering.store(true, Ordering::SeqCst);
        match message {
            WebSocketMessage::Text(text) => wire.receive_text(&text).await,
            WebSocketMessage::Binary(_) => wire.receive_binary().await,
        }
        answering.store(false, Ordering::SeqCst);
        if ended.load(Ordering::SeqCst) {
            return Ok(());
        }
    }
    wire.disconnect().await;
    Ok(())
}

/// Writes the follow's messages in order, up to its terminal one or its end.
async fn write_responses(writer: &WebSocketWriter, mut outbound: DaemonLogFollowOutbound) -> Result<(), LogFollowFailure> {
    loop {
        match outbound.next().await {
            Ok(Some(response)) => {
                writer.send_text(&response.text).await.map_err(LogFollowFailure::Socket)?;
                if response.terminal {
                    return Ok(());
                }
            }
            Ok(None) => return Ok(()),
            Err(error) => return Err(LogFollowFailure::Output(error)),
        }
    }
}
