//! One `/v0/screen-streams` connection over its socket: the client's controls, the media, the
//! touches and the one writer they share, until the stream ends.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::watch;
use trail_base::{Buffering, EventStream, Yielded, event_stream};
use trail_logging::{LogValue, Logger};

use super::daemon_web_socket::{
    DaemonWebSocket, NORMAL_CLOSURE, WebSocketError, WebSocketMessage, WebSocketReader, WebSocketWriter,
};
use super::http_daemon_host_transport::until_stopping;
use super::{DaemonScreenStreamOutboundMailbox, DaemonScreenStreamOutboundSequencer};
use crate::wire::{
    DaemonScreenStreamCloseDisposition, DaemonScreenStreamMediaError, DaemonScreenStreamOutbound,
    DaemonScreenStreamWireSession,
};

const GOING_AWAY: u16 = 1001;
const PROTOCOL_ERROR: u16 = 1002;
const POLICY_VIOLATION: u16 = 1008;
const MESSAGE_TOO_LARGE: u16 = 1009;
const UNEXPECTED_SERVER_ERROR: u16 = 1011;

/// The five parts of a connection; the first to end ends the others.
const STREAM_TASK_COUNT: u64 = 5;

/// What the client sent, as the control reader hands it on.
enum Control {
    Text(String),
    Binary,
}

/// Why one part of the connection gave up.
pub(super) enum StreamFailure {
    Socket(WebSocketError),
    /// The protocol could not make a message.
    Wire,
    Media(DaemonScreenStreamMediaError),
}

impl StreamFailure {
    pub(super) fn type_name(&self) -> &'static str {
        match self {
            Self::Socket(error) => error.type_name(),
            Self::Wire => "TrailError",
            Self::Media(error) => error.type_name(),
        }
    }

    /// The close a failure ends the connection with: a message the protocol refuses closes with
    /// its own code, anything else with `1011`.
    pub(super) fn close_code(&self) -> u16 {
        match self {
            Self::Socket(WebSocketError::Message(code)) => *code,
            _ => UNEXPECTED_SERVER_ERROR,
        }
    }
}

/// How a connection's stream ended.
pub(super) enum ScreenStreamEnding {
    /// The stream ended; `reader_stopped` when the client's side was no longer being read.
    Finished {
        reader_stopped: bool,
    },
    Failed {
        failure: StreamFailure,
        reader_stopped: bool,
    },
    /// The listener stopped.
    Stopped,
}

/// Serves the stream until one of its parts ends, then ends the others. A control the client
/// sent is answered to its end even then, so an open never stops halfway.
pub(super) async fn serve_screen_stream<S>(
    socket: &mut DaemonWebSocket<S>,
    wire: &Arc<DaemonScreenStreamWireSession>,
    mailbox: &Arc<DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>>,
    sequencer: &DaemonScreenStreamOutboundSequencer,
    connection_id: &str,
    stopping: &mut watch::Receiver<bool>,
    logger: Logger,
) -> ScreenStreamEnding
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let (controls_in, controls) = event_stream::<Control>(Buffering::Newest(2));
    let ended = AtomicBool::new(false);
    let answering = AtomicBool::new(false);
    let writer = socket.writer.clone();
    mailbox.set_active_stream_task_count(STREAM_TASK_COUNT);

    let reading = read_controls(&mut socket.reader, controls_in, wire, mailbox, sequencer);
    let controlling = answer_controls(controls, wire, mailbox, sequencer, &ended, &answering);
    let touching = forward_touches(wire, mailbox, sequencer, connection_id, logger);
    let showing = forward_media(wire, mailbox, sequencer, connection_id, logger);
    let writing = write_messages(&writer, wire, mailbox, sequencer);
    tokio::pin!(reading, controlling, touching, showing, writing);

    let mut reader_stopped = true;
    let mut controls_done = false;
    let first = tokio::select! {
        () = until_stopping(stopping) => None,
        read = &mut reading => {
            reader_stopped = false;
            Some(read)
        }
        answered = &mut controlling => {
            controls_done = true;
            Some(answered)
        }
        touched = &mut touching => Some(touched),
        shown = &mut showing => Some(shown),
        written = &mut writing => Some(written),
    };
    ended.store(true, Ordering::SeqCst);
    let Some(mut outcome) = first else {
        return stop(wire, mailbox, sequencer).await;
    };
    // A control being answered finishes, as its open or close cannot stop halfway; the others
    // stop where they are.
    if !controls_done && answering.load(Ordering::SeqCst) {
        tokio::select! {
            () = until_stopping(stopping) => return stop(wire, mailbox, sequencer).await,
            answered = &mut controlling => {
                if outcome.is_ok() {
                    outcome = answered;
                }
            }
        }
    }
    mailbox.set_active_stream_task_count(0);
    match outcome {
        Ok(()) => ScreenStreamEnding::Finished { reader_stopped },
        Err(failure) => {
            wire.disconnect().await;
            sequencer.abort();
            ScreenStreamEnding::Failed { failure, reader_stopped }
        }
    }
}

async fn stop(
    wire: &DaemonScreenStreamWireSession,
    mailbox: &DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>,
    sequencer: &DaemonScreenStreamOutboundSequencer,
) -> ScreenStreamEnding {
    mailbox.set_active_stream_task_count(0);
    wire.cancel().await;
    sequencer.abort();
    ScreenStreamEnding::Stopped
}

/// Reads the client's messages into the bounded control queue. A client that gets more than two
/// controls ahead is failed; the client leaving ends the stream at once, even while an open waits.
async fn read_controls<S>(
    reader: &mut WebSocketReader<S>,
    controls: trail_base::EventSender<Control>,
    wire: &DaemonScreenStreamWireSession,
    mailbox: &DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>,
    sequencer: &DaemonScreenStreamOutboundSequencer,
) -> Result<(), StreamFailure>
where
    S: AsyncRead + AsyncWrite + Send + 'static,
{
    let read = loop {
        let message = match reader.next_message().await {
            Ok(Some(message)) => message,
            Ok(None) => break Ok(()),
            Err(error) => break Err(StreamFailure::Socket(error)),
        };
        let control = match message {
            WebSocketMessage::Text(text) => Control::Text(text),
            WebSocketMessage::Binary(_) => Control::Binary,
        };
        match controls.send(control) {
            Yielded::Enqueued => {}
            Yielded::Dropped(_) => match wire.controls_overloaded().await {
                Ok(Some(terminal)) => {
                    if !sequencer.send(terminal).await {
                        wire.disconnect().await;
                        sequencer.abort();
                        return Ok(());
                    }
                    mailbox.finish_and_wait().await;
                    return Ok(());
                }
                Ok(None) => return Ok(()),
                Err(_) => break Err(StreamFailure::Wire),
            },
            Yielded::Terminated(_) => return Ok(()),
        }
    };
    wire.disconnect().await;
    sequencer.abort();
    // Dropping `controls` here, as on every return, ends the control queue.
    read
}

/// Answers the controls one at a time, each to its end.
async fn answer_controls(
    mut controls: EventStream<Control>,
    wire: &DaemonScreenStreamWireSession,
    mailbox: &DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>,
    sequencer: &DaemonScreenStreamOutboundSequencer,
    ended: &AtomicBool,
    answering: &AtomicBool,
) -> Result<(), StreamFailure> {
    while let Some(control) = controls.next().await {
        if ended.load(Ordering::SeqCst) {
            return Ok(());
        }
        answering.store(true, Ordering::SeqCst);
        let response = match control {
            Control::Text(text) => wire.receive_text(&text).await,
            Control::Binary => wire.receive_binary().await,
        };
        answering.store(false, Ordering::SeqCst);
        let Some(response) = response.map_err(|_| StreamFailure::Wire)? else { continue };
        let terminal = response.is_terminal();
        if !sequencer.send(response).await {
            wire.disconnect().await;
            sequencer.abort();
            return Ok(());
        }
        // Media never overtakes the event that gives the client its stream and Session.
        wire.mark_opened_event_enqueued();
        if terminal {
            mailbox.finish_and_wait().await;
            return Ok(());
        }
        if ended.load(Ordering::SeqCst) {
            return Ok(());
        }
    }
    if !ended.load(Ordering::SeqCst) {
        mailbox.wait_until_drained().await;
    }
    Ok(())
}

/// `stream.touch`: the device's touches from anyone but this stream's lease, through the same
/// ordered writer as the media. It never ends the stream itself: without touches (an open that
/// failed) and once they end (the stream closed) it waits, like the media, for the last message to
/// be written.
async fn forward_touches(
    wire: &DaemonScreenStreamWireSession,
    mailbox: &DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>,
    sequencer: &DaemonScreenStreamOutboundSequencer,
    connection_id: &str,
    logger: Logger,
) -> Result<(), StreamFailure> {
    let Some(mut touches) = wire.touches().await else {
        mailbox.wait_until_drained().await;
        return Ok(());
    };
    while let Some(touch) = touches.next().await {
        let message = match wire.touch_message(&touch) {
            Ok(message) => message,
            Err(error) => {
                logger.debug(
                    "Screen stream touch event encoding failed",
                    &[("connection", LogValue::id(connection_id)), ("error.type", LogValue::error_type(&error))],
                );
                continue;
            }
        };
        // The stream stopped streaming: its last message belongs to the others.
        let Some(message) = message else { break };
        if !sequencer.send(message).await {
            wire.disconnect().await;
            sequencer.abort();
            return Ok(());
        }
    }
    mailbox.wait_until_drained().await;
    Ok(())
}

async fn forward_media(
    wire: &DaemonScreenStreamWireSession,
    mailbox: &DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>,
    sequencer: &DaemonScreenStreamOutboundSequencer,
    connection_id: &str,
    logger: Logger,
) -> Result<(), StreamFailure> {
    loop {
        match wire.next_media().await {
            Ok(Some(message)) => {
                let terminal = message.is_terminal();
                if !sequencer.send(message).await {
                    let pending_sends = mailbox.statistics_snapshot().pending_send_count;
                    logger.debug(
                        "Screen stream media could not reach the writer; closing",
                        &[
                            ("connection", LogValue::id(connection_id)),
                            ("pendingSends", LogValue::public(pending_sends)),
                        ],
                    );
                    wire.disconnect().await;
                    sequencer.abort();
                    return Ok(());
                }
                if terminal {
                    mailbox.finish_and_wait().await;
                    return Ok(());
                }
            }
            Ok(None) => {
                // A close from the controls owns the last message: it is written before this ends.
                mailbox.wait_until_drained().await;
                return Ok(());
            }
            Err(DaemonScreenStreamMediaError::Terminal(terminal)) => {
                match wire.media_failed(&terminal).await {
                    Ok(message) => {
                        if let Some(message) = message
                            && !sequencer.send(message).await
                        {
                            wire.disconnect().await;
                            sequencer.abort();
                            return Ok(());
                        }
                        mailbox.finish_and_wait().await;
                    }
                    Err(error) => {
                        wire.disconnect().await;
                        sequencer.abort();
                        logger.debug(
                            "Screen stream terminal event encoding failed",
                            &[
                                ("connection", LogValue::id(connection_id)),
                                ("error.type", LogValue::error_type(&error)),
                            ],
                        );
                    }
                }
                return Ok(());
            }
            Err(error) => {
                wire.disconnect().await;
                sequencer.abort();
                return Err(StreamFailure::Media(error));
            }
        }
    }
}

/// The one writer: messages in the order the mailbox hands them over, a binary message as its
/// header and payload, and after the last text the close its disposition names.
async fn write_messages(
    writer: &WebSocketWriter,
    wire: &DaemonScreenStreamWireSession,
    mailbox: &DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>,
    sequencer: &DaemonScreenStreamOutboundSequencer,
) -> Result<(), StreamFailure> {
    let written: Result<(), WebSocketError> = async {
        while let Some(message) = mailbox.next().await {
            match message {
                DaemonScreenStreamOutbound::Text { text, terminal } => {
                    writer.send_text(&text).await?;
                    if terminal {
                        writer.close(close_code(wire.close_disposition())).await?;
                        mailbox.did_write();
                        return Ok(());
                    }
                }
                DaemonScreenStreamOutbound::Binary(segments) => {
                    writer.send_binary(vec![segments.header, segments.payload]).await?;
                }
                DaemonScreenStreamOutbound::BinarySynchronizationPoint { configuration, keyframe } => {
                    for segments in [configuration, keyframe] {
                        writer.send_binary(vec![segments.header, segments.payload]).await?;
                    }
                }
            }
            mailbox.did_write();
        }
        Ok(())
    }
    .await;
    if let Err(error) = written {
        wire.disconnect().await;
        sequencer.abort();
        return Err(StreamFailure::Socket(error));
    }
    Ok(())
}

fn close_code(disposition: DaemonScreenStreamCloseDisposition) -> u16 {
    match disposition {
        DaemonScreenStreamCloseDisposition::Normal => NORMAL_CLOSURE,
        DaemonScreenStreamCloseDisposition::GoingAway => GOING_AWAY,
        DaemonScreenStreamCloseDisposition::ProtocolError => PROTOCOL_ERROR,
        DaemonScreenStreamCloseDisposition::PolicyViolation => POLICY_VIOLATION,
        DaemonScreenStreamCloseDisposition::MessageTooLarge => MESSAGE_TOO_LARGE,
        DaemonScreenStreamCloseDisposition::UnexpectedServerError => UNEXPECTED_SERVER_ERROR,
    }
}
