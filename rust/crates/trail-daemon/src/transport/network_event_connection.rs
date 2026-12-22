//! One `/v0/network-events` socket: the client's messages answered one at a time, the stream's
//! events beside them once it opened, both written in their wire order.

use std::io;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use futures_util::FutureExt;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::watch;
use trail_logging::{LogValue, Logger};

use super::daemon_host_transport::DaemonObservationTransportOpenGate;
use super::daemon_network_event_outbound_sequencer::DaemonNetworkEventOutboundSequencer;
use super::daemon_web_socket::{DaemonWebSocket, WebSocketError, WebSocketMessage, WebSocketReader, WebSocketWriter};
use super::http_daemon_host_transport::until_stopping;
use crate::wire::{DaemonNetworkEventWireResponse, DaemonNetworkEventWireSession};

/// Why one side of the connection gave up.
enum NetworkEventFailure {
    /// Reading the client's messages failed.
    Socket(WebSocketError),
    /// Writing failed: the client is gone.
    Write(io::Error),
    /// An answer or an event did not fit the message limit.
    Wire,
}

impl NetworkEventFailure {
    fn type_name(&self) -> &'static str {
        match self {
            Self::Socket(error) => error.type_name(),
            Self::Write(error) => match error.get_ref().and_then(|inner| inner.downcast_ref::<WebSocketError>()) {
                Some(error) => error.type_name(),
                None => "IOError",
            },
            Self::Wire => "TrailError",
        }
    }
}

/// Which side ended first.
enum First {
    Reader(Result<(), NetworkEventFailure>),
    Producer(Result<(), NetworkEventFailure>),
}

/// Serves the stream until it ends, the client leaves or the listener stops, and leaves no
/// Session behind. Answers whether the socket's normal close should then wait for the client's own
/// close, which it does unless the client's side was no longer being read; `None` once the
/// listener stops and nothing more goes out.
///
/// The close is a normal one even when a side failed: the failure is logged, and a frame the
/// connection could not take was already answered with its own code.
pub(super) async fn serve_network_events<S>(
    socket: &mut DaemonWebSocket<S>,
    wire: &DaemonNetworkEventWireSession,
    connection_id: &str,
    stopping: &mut watch::Receiver<bool>,
    logger: Logger,
) -> Option<bool>
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let sequencer = DaemonNetworkEventOutboundSequencer::new(text_writer(socket.writer.clone()));
    let open_gate = DaemonObservationTransportOpenGate::new();
    let ended = AtomicBool::new(false);
    let answering = AtomicBool::new(false);
    let mut reading = Box::pin(read_messages(&mut socket.reader, wire, &sequencer, &open_gate, &ended, &answering));
    let mut producing = Box::pin(produce_events(wire, &sequencer, &open_gate));
    let first = tokio::select! {
        () = until_stopping(stopping) => None,
        read = &mut reading => Some(First::Reader(read)),
        produced = &mut producing => Some(First::Producer(produced)),
    };
    ended.store(true, Ordering::SeqCst);
    // An event the stream still has for the client has no writer from here on.
    drop(producing);
    let connection = || ("connection", LogValue::id(connection_id));
    let (outcome, reader_stopped) = match first {
        None => {
            // A message being answered runs to its end; an open under way then closes what it
            // opened.
            wire.cancel().await;
            if answering.load(Ordering::SeqCst) {
                drop(reading.await);
            }
            logger.debug("Network event WebSocket handler was cancelled", &[connection()]);
            return None;
        }
        Some(First::Reader(read)) => (read, false),
        Some(First::Producer(produced)) => {
            let mut outcome = produced;
            if answering.load(Ordering::SeqCst) {
                let read = reading.await;
                if outcome.is_ok() {
                    outcome = read;
                }
            }
            (outcome, true)
        }
    };
    sequencer.finish();
    if let Err(failure) = outcome {
        wire.disconnect().await;
        logger.debug(
            "Network event WebSocket transport ended with an error",
            &[connection(), ("error.type", LogValue::public(failure.type_name()))],
        );
    }
    Some(!reader_stopped)
}

/// The sequencer's writer: one text frame per response.
fn text_writer(writer: Arc<WebSocketWriter>) -> super::DaemonNetworkEventWriter {
    Box::new(move |text| {
        let writer = writer.clone();
        async move {
            writer.send_text(&text).await.map_err(|error| match error {
                WebSocketError::Io(error) => error,
                other => io::Error::other(other),
            })
        }
        .boxed()
    })
}

/// Hands each message to the protocol and writes its answer before reading the next. The first
/// answer that goes out (the stream's `opened`) lets the events follow; a terminal one, or the
/// client leaving, ends the stream.
async fn read_messages<S>(
    reader: &mut WebSocketReader<S>,
    wire: &DaemonNetworkEventWireSession,
    sequencer: &DaemonNetworkEventOutboundSequencer,
    open_gate: &DaemonObservationTransportOpenGate,
    ended: &AtomicBool,
    answering: &AtomicBool,
) -> Result<(), NetworkEventFailure>
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    loop {
        let message = match reader.next_message().await {
            Ok(Some(message)) => message,
            Ok(None) => break,
            Err(error) => {
                open_gate.terminate();
                return Err(NetworkEventFailure::Socket(error));
            }
        };
        answering.store(true, Ordering::SeqCst);
        let answered = answer(wire, sequencer, message).await;
        answering.store(false, Ordering::SeqCst);
        match answered {
            Ok(Answered::Nothing) => {}
            Ok(Answered::Written) => open_gate.open(),
            Ok(Answered::Ended) => {
                open_gate.terminate();
                return Ok(());
            }
            Err(failure) => {
                open_gate.terminate();
                return Err(failure);
            }
        }
        if ended.load(Ordering::SeqCst) {
            return Ok(());
        }
    }
    wire.disconnect().await;
    open_gate.terminate();
    Ok(())
}

/// What became of one message's answer.
enum Answered {
    Nothing,
    Written,
    /// The answer was terminal, or the stream had already ended.
    Ended,
}

async fn answer(
    wire: &DaemonNetworkEventWireSession,
    sequencer: &DaemonNetworkEventOutboundSequencer,
    message: WebSocketMessage,
) -> Result<Answered, NetworkEventFailure> {
    let response = match message {
        WebSocketMessage::Text(text) => wire.receive_text(&text).await,
        WebSocketMessage::Binary(_) => wire.receive_binary().await,
    }
    .map_err(|_| NetworkEventFailure::Wire)?;
    let Some(response) = response else { return Ok(Answered::Nothing) };
    send(sequencer, response).await.map(|going_on| if going_on { Answered::Written } else { Answered::Ended })
}

/// Writes the stream's events once its `opened` went out, up to its terminal one or its end.
async fn produce_events(
    wire: &DaemonNetworkEventWireSession,
    sequencer: &DaemonNetworkEventOutboundSequencer,
    open_gate: &DaemonObservationTransportOpenGate,
) -> Result<(), NetworkEventFailure> {
    if !open_gate.wait_until_opened().await {
        return Ok(());
    }
    loop {
        let Some(response) = wire.next_event().await.map_err(|_| NetworkEventFailure::Wire)? else { return Ok(()) };
        if !send(sequencer, response).await? {
            return Ok(());
        }
    }
}

/// True when the stream goes on after `response`: it was written and was not terminal.
async fn send(
    sequencer: &DaemonNetworkEventOutboundSequencer,
    response: DaemonNetworkEventWireResponse,
) -> Result<bool, NetworkEventFailure> {
    let terminal = response.terminal;
    let written = sequencer.send(response).await.map_err(NetworkEventFailure::Write)?;
    Ok(written && !terminal)
}
