//! The daemon's end of a WebSocket on an upgraded HTTP/1.1 connection (RFC 6455).
//!
//! The reader takes the client's frames up to the channel's limit and answers pings and the
//! client's close on the way. The writer sends whole frames in order from a task of its own, so a
//! frame that has started goes out complete even when whoever asked for it stops waiting. The
//! daemon's frames are never masked; a client's frames are taken masked or not.
//!
//! What a client gets back for each fault: a frame over the limit fails the connection with
//! `1009`, a fragmented or oversized control frame with `1002`; both close the socket right after.
//! A reserved opcode or reserved bits on a data frame get a `1002` close and the connection then
//! waits for the client's close. A message that breaks the protocol (a continuation out of place,
//! a fragmented message over the limit, text that is not UTF-8) is an error for the channel's
//! handler, which ends and closes with `1000`. The client's own close is answered with `1000`, or
//! `1002` when its code is not one the protocol allows, its body is one byte or its reason is not
//! UTF-8.

use std::io;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use hyper::body::Bytes;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadHalf, WriteHalf};
use tokio::sync::{mpsc, oneshot};
use trail_base::OwnedTask;

const CONTINUATION: u8 = 0x0;
const TEXT: u8 = 0x1;
const BINARY: u8 = 0x2;
const CLOSE: u8 = 0x8;
const PING: u8 = 0x9;
const PONG: u8 = 0xA;

/// The longest payload a control frame may carry.
const MAXIMUM_CONTROL_PAYLOAD: usize = 125;

pub(super) const NORMAL_CLOSURE: u16 = 1000;
pub(super) const PROTOCOL_ERROR: u16 = 1002;
pub(super) const DATA_INCONSISTENT_WITH_MESSAGE: u16 = 1007;
pub(super) const MESSAGE_TOO_LARGE: u16 = 1009;

/// A whole message from the client.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum WebSocketMessage {
    Text(String),
    Binary(Vec<u8>),
}

/// Why reading or writing a WebSocket stopped.
#[derive(Debug)]
pub(super) enum WebSocketError {
    /// The client's message broke the protocol; carries the close code it calls for.
    Message(u16),
    /// A frame the connection cannot take; the connection was failed with this code.
    Frame(u16),
    /// Nothing more goes out: a close was sent or the connection failed.
    OutputFinished,
    Io(io::Error),
}

impl WebSocketError {
    /// The type the daemon logs for this error.
    pub(super) fn type_name(&self) -> &'static str {
        match self {
            Self::Message(_) => "InternalError",
            Self::Frame(_) => "NIOWebSocketError",
            Self::OutputFinished => "NIOAsyncWriterError",
            Self::Io(_) => "IOError",
        }
    }
}

impl From<io::Error> for WebSocketError {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

impl std::fmt::Display for WebSocketError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Message(code) => write!(formatter, "message refused with close code {code}"),
            Self::Frame(code) => write!(formatter, "frame refused with close code {code}"),
            Self::OutputFinished => formatter.write_str("the connection's output has finished"),
            Self::Io(error) => write!(formatter, "{error}"),
        }
    }
}

impl std::error::Error for WebSocketError {}

/// Where the close handshake stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ClosePhase {
    Open,
    /// The daemon sent its close and waits for the client's.
    Closing,
    /// A close came from the client.
    Closed,
}

/// One frame as the client sent it, its payload unmasked.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Frame {
    fin: bool,
    reserved_bits: u8,
    opcode: u8,
    payload: Vec<u8>,
}

enum Parsed {
    /// A whole frame and the bytes it took.
    Frame(Frame, usize),
    /// The bytes the frame needs before it can be read, as far as they are known.
    NeedMore(usize),
}

/// Reads the frame at the start of `buffer`. A frame over the limit, a fragmented control frame
/// and a control frame over 125 bytes fail as soon as the length is known, with the close code
/// that answers them.
fn parse_frame(buffer: &[u8], maximum_frame_bytes: usize) -> Result<Parsed, u16> {
    let (first, second) = match buffer {
        [first, second, ..] => (*first, *second),
        _ => return Ok(Parsed::NeedMore(2)),
    };
    let fin = first & 0x80 != 0;
    let reserved_bits = (first >> 4) & 0x07;
    let opcode = first & 0x0F;
    let masked = second & 0x80 != 0;
    let (length, mut offset) = match second & 0x7F {
        126 => match buffer.get(2..4) {
            Some(&[high, low]) => (u64::from(u16::from_be_bytes([high, low])), 4),
            _ => return Ok(Parsed::NeedMore(4)),
        },
        127 => match buffer.get(2..10).and_then(|bytes| <[u8; 8]>::try_from(bytes).ok()) {
            Some(bytes) => (u64::from_be_bytes(bytes), 10),
            None => return Ok(Parsed::NeedMore(10)),
        },
        short => (u64::from(short), 2),
    };
    let length =
        usize::try_from(length).ok().filter(|length| *length <= maximum_frame_bytes).ok_or(MESSAGE_TOO_LARGE)?;
    let control = opcode & 0x08 != 0;
    if control && !fin {
        return Err(PROTOCOL_ERROR);
    }
    if control && length > MAXIMUM_CONTROL_PAYLOAD {
        return Err(PROTOCOL_ERROR);
    }
    let mask = if masked {
        let Some(key) = buffer.get(offset..offset + 4).and_then(|key| <[u8; 4]>::try_from(key).ok()) else {
            return Ok(Parsed::NeedMore(offset + 4 + length));
        };
        offset += 4;
        Some(key)
    } else {
        None
    };
    let end = offset + length;
    let Some(payload) = buffer.get(offset..end) else { return Ok(Parsed::NeedMore(end)) };
    let mut payload = payload.to_vec();
    if let Some(key) = mask {
        for (index, byte) in payload.iter_mut().enumerate() {
            *byte ^= key[index % 4];
        }
    }
    Ok(Parsed::Frame(Frame { fin, reserved_bits, opcode, payload }, end))
}

/// The code that answers a client's close: `1000`, or `1002` for a code the protocol does not
/// allow, a one-byte body or a reason that is not UTF-8.
fn close_reply(payload: &[u8]) -> u16 {
    let reason = payload.get(2..).unwrap_or_default();
    if !reason.is_empty() && std::str::from_utf8(reason).is_err() {
        return PROTOCOL_ERROR;
    }
    match payload {
        [] => NORMAL_CLOSURE,
        [high, low, ..] => match u16::from_be_bytes([*high, *low]) {
            1000..=1003 | 1007..=1011 | 3000..=4999 => NORMAL_CLOSURE,
            _ => PROTOCOL_ERROR,
        },
        [_] => PROTOCOL_ERROR,
    }
}

/// The header of a final frame of `length` bytes.
fn frame_header(opcode: u8, length: usize) -> Bytes {
    let mut header = Vec::with_capacity(10);
    header.push(0x80 | opcode);
    match (u8::try_from(length), u16::try_from(length)) {
        (Ok(short), _) if short < 126 => header.push(short),
        (_, Ok(medium)) => {
            header.push(126);
            header.extend_from_slice(&medium.to_be_bytes());
        }
        _ => {
            header.push(127);
            header.extend_from_slice(&u64::try_from(length).unwrap_or(u64::MAX).to_be_bytes());
        }
    }
    Bytes::from(header)
}

fn close_frame(code: u16) -> Vec<Bytes> {
    let [high, low] = code.to_be_bytes();
    vec![Bytes::from(vec![0x80 | CLOSE, 2, high, low])]
}

/// What the writer task does once a frame is out.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum After {
    Continue,
    /// The frame was a close: shut the writing side and write nothing more.
    FinishOutput,
}

struct Outgoing {
    parts: Vec<Bytes>,
    after: After,
    written: oneshot::Sender<io::Result<()>>,
}

struct WriterState {
    phase: ClosePhase,
    output_finished: bool,
}

/// The writing end, shared by the channel's handler and the reader that answers the client.
pub(super) struct WebSocketWriter {
    state: Mutex<WriterState>,
    frames: mpsc::UnboundedSender<Outgoing>,
    _task: OwnedTask<()>,
}

impl WebSocketWriter {
    fn new<W: AsyncWrite + Unpin + Send + 'static>(io: W) -> Arc<Self> {
        let (frames, queue) = mpsc::unbounded_channel();
        Arc::new(Self {
            state: Mutex::new(WriterState { phase: ClosePhase::Open, output_finished: false }),
            frames,
            _task: OwnedTask::spawn(write_frames(io, queue)),
        })
    }

    fn state(&self) -> MutexGuard<'_, WriterState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(super) fn phase(&self) -> ClosePhase {
        self.state().phase
    }

    /// One text message, as one frame.
    pub(super) async fn send_text(&self, text: &str) -> Result<(), WebSocketError> {
        self.send(TEXT, vec![Bytes::copy_from_slice(text.as_bytes())]).await
    }

    /// One binary message made of `parts` in order, as one frame; the parts are written as they
    /// are, never joined.
    pub(super) async fn send_binary(&self, parts: Vec<Bytes>) -> Result<(), WebSocketError> {
        self.send(BINARY, parts).await
    }

    async fn send(&self, opcode: u8, payload: Vec<Bytes>) -> Result<(), WebSocketError> {
        let length = payload.iter().map(Bytes::len).sum();
        let mut parts = Vec::with_capacity(payload.len() + 1);
        parts.push(frame_header(opcode, length));
        parts.extend(payload);
        let written = {
            let state = self.state();
            if state.output_finished {
                return Err(WebSocketError::OutputFinished);
            }
            self.enqueue(parts, After::Continue)?
        };
        Self::outcome(written).await
    }

    /// Sends a close with `code` unless a close already went out or came in; nothing goes out
    /// after it. `Err` when the connection's output had already finished.
    pub(super) async fn close(&self, code: u16) -> Result<(), WebSocketError> {
        let written = {
            let mut state = self.state();
            if state.phase != ClosePhase::Open {
                return Ok(());
            }
            state.phase = ClosePhase::Closing;
            if state.output_finished {
                return Err(WebSocketError::OutputFinished);
            }
            state.output_finished = true;
            self.enqueue(close_frame(code), After::FinishOutput)?
        };
        Self::outcome(written).await
    }

    /// Answers the client's close, once: a close from the client after the daemon's own only ends
    /// the handshake.
    async fn answer_close(&self, frame: &Frame) {
        if frame.reserved_bits != 0 {
            // The other side may have gone already; there is nothing to do about a failed write.
            let _ = self.close(PROTOCOL_ERROR).await;
            return;
        }
        let written = {
            let mut state = self.state();
            match state.phase {
                ClosePhase::Open => {
                    state.phase = ClosePhase::Closed;
                    if state.output_finished {
                        return;
                    }
                    state.output_finished = true;
                    match self.enqueue(close_frame(close_reply(&frame.payload)), After::FinishOutput) {
                        Ok(written) => written,
                        Err(_) => return,
                    }
                }
                ClosePhase::Closing => {
                    state.phase = ClosePhase::Closed;
                    return;
                }
                ClosePhase::Closed => return,
            }
        };
        // The other side may have gone already; there is nothing to do about a failed write.
        let _ = Self::outcome(written).await;
    }

    /// Answers a ping while the connection is open.
    async fn answer_ping(&self, payload: Vec<u8>) {
        let written = {
            let state = self.state();
            if state.phase != ClosePhase::Open || state.output_finished {
                return;
            }
            let parts = vec![frame_header(PONG, payload.len()), Bytes::from(payload)];
            match self.enqueue(parts, After::Continue) {
                Ok(written) => written,
                Err(_) => return,
            }
        };
        // A pong that cannot be written leaves the reader to find the broken connection.
        let _ = Self::outcome(written).await;
    }

    /// Fails the connection: a close with `code` goes out whatever was said before, and nothing
    /// after it.
    async fn fail(&self, code: u16) {
        let written = {
            let mut state = self.state();
            if state.output_finished {
                return;
            }
            state.output_finished = true;
            match self.enqueue(close_frame(code), After::FinishOutput) {
                Ok(written) => written,
                Err(_) => return,
            }
        };
        // The other side may have gone already; nothing more goes out either way.
        let _ = Self::outcome(written).await;
    }

    fn enqueue(&self, parts: Vec<Bytes>, after: After) -> Result<oneshot::Receiver<io::Result<()>>, WebSocketError> {
        let (written, outcome) = oneshot::channel();
        self.frames.send(Outgoing { parts, after, written }).map_err(|_| WebSocketError::OutputFinished)?;
        Ok(outcome)
    }

    async fn outcome(written: oneshot::Receiver<io::Result<()>>) -> Result<(), WebSocketError> {
        match written.await {
            Ok(result) => result.map_err(WebSocketError::Io),
            // The task stopped before this frame, after an earlier write failed.
            Err(_) => Err(WebSocketError::OutputFinished),
        }
    }
}

/// Writes frames in the order they were queued until a close goes out or a write fails.
async fn write_frames<W: AsyncWrite + Unpin>(mut io: W, mut queue: mpsc::UnboundedReceiver<Outgoing>) {
    while let Some(outgoing) = queue.recv().await {
        let result = write_parts(&mut io, &outgoing.parts, outgoing.after).await;
        let finished = outgoing.after == After::FinishOutput || result.is_err();
        // Whoever queued the frame may have stopped waiting for it.
        let _ = outgoing.written.send(result);
        if finished {
            return;
        }
    }
}

async fn write_parts<W: AsyncWrite + Unpin>(io: &mut W, parts: &[Bytes], after: After) -> io::Result<()> {
    for part in parts {
        io.write_all(part).await?;
    }
    io.flush().await?;
    if after == After::FinishOutput {
        io.shutdown().await?;
    }
    Ok(())
}

/// The reading end, which answers pings and the client's close through the writer.
pub(super) struct WebSocketReader<S> {
    io: ReadHalf<S>,
    buffer: Vec<u8>,
    maximum_message_bytes: usize,
    writer: Arc<WebSocketWriter>,
    /// What was read ahead and is still to be handed out.
    peeked: Option<Result<Option<WebSocketMessage>, WebSocketError>>,
}

impl<S: AsyncRead + AsyncWrite + Send + 'static> WebSocketReader<S> {
    /// The next message when it is text, left for [`Self::next_message`] like any other outcome.
    pub(super) async fn peek_text(&mut self) -> Option<&str> {
        if self.peeked.is_none() {
            self.peeked = Some(self.read_message().await);
        }
        match &self.peeked {
            Some(Ok(Some(WebSocketMessage::Text(text)))) => Some(text),
            _ => None,
        }
    }

    /// Hands out `message` in place of the one read ahead.
    pub(super) fn replace_peeked(&mut self, message: WebSocketMessage) {
        self.peeked = Some(Ok(Some(message)));
    }

    /// The next whole message; `None` once the client closed or the connection ended between
    /// messages.
    pub(super) async fn next_message(&mut self) -> Result<Option<WebSocketMessage>, WebSocketError> {
        match self.peeked.take() {
            Some(read) => read,
            None => self.read_message().await,
        }
    }

    async fn read_message(&mut self) -> Result<Option<WebSocketMessage>, WebSocketError> {
        let Some(first) = self.next_data_frame().await? else { return Ok(None) };
        let text = match first.opcode {
            TEXT => true,
            BINARY => false,
            _ => return Err(WebSocketError::Message(PROTOCOL_ERROR)),
        };
        let mut data = first.payload;
        if first.fin {
            return Self::message(text, data);
        }
        while let Some(frame) = self.next_data_frame().await? {
            if frame.opcode != CONTINUATION {
                return Err(WebSocketError::Message(PROTOCOL_ERROR));
            }
            if data.len() + frame.payload.len() > self.maximum_message_bytes {
                return Err(WebSocketError::Message(MESSAGE_TOO_LARGE));
            }
            data.extend_from_slice(&frame.payload);
            if frame.fin {
                return Self::message(text, data);
            }
        }
        Ok(None)
    }

    fn message(text: bool, data: Vec<u8>) -> Result<Option<WebSocketMessage>, WebSocketError> {
        if !text {
            return Ok(Some(WebSocketMessage::Binary(data)));
        }
        match String::from_utf8(data) {
            Ok(text) => Ok(Some(WebSocketMessage::Text(text))),
            Err(_) => Err(WebSocketError::Message(DATA_INCONSISTENT_WITH_MESSAGE)),
        }
    }

    /// The next text, binary or continuation frame. Control frames are answered on the way; a
    /// reserved opcode or reserved bits on a data frame get a `1002` close and reading goes on.
    async fn next_data_frame(&mut self) -> Result<Option<Frame>, WebSocketError> {
        loop {
            let Some(frame) = self.read_frame().await? else { return Ok(None) };
            match frame.opcode {
                CLOSE => {
                    self.writer.answer_close(&frame).await;
                    return Ok(None);
                }
                PING => self.writer.answer_ping(frame.payload).await,
                PONG => {}
                CONTINUATION | TEXT | BINARY if frame.reserved_bits == 0 => return Ok(Some(frame)),
                _ => {
                    // The other side may have gone already; reading finds out.
                    let _ = self.writer.close(PROTOCOL_ERROR).await;
                }
            }
        }
    }

    /// Reads until the client's close or the end of the connection, answering only the close.
    pub(super) async fn finish_closing(&mut self) {
        loop {
            match self.read_frame().await {
                Ok(Some(frame)) if frame.opcode == CLOSE => {
                    self.writer.answer_close(&frame).await;
                    return;
                }
                Ok(Some(_)) => {}
                Ok(None) | Err(_) => return,
            }
        }
    }

    /// The next frame; `None` when the connection ends between frames. A frame read in part
    /// stays buffered, so a read that is dropped loses nothing.
    async fn read_frame(&mut self) -> Result<Option<Frame>, WebSocketError> {
        loop {
            match parse_frame(&self.buffer, self.maximum_message_bytes) {
                Ok(Parsed::Frame(frame, used)) => {
                    self.buffer.drain(..used);
                    return Ok(Some(frame));
                }
                Ok(Parsed::NeedMore(needed)) => self.buffer.reserve(needed.saturating_sub(self.buffer.len())),
                Err(code) => {
                    self.writer.fail(code).await;
                    return Err(WebSocketError::Frame(code));
                }
            }
            if self.io.read_buf(&mut self.buffer).await? == 0 {
                return if self.buffer.is_empty() {
                    Ok(None)
                } else {
                    Err(WebSocketError::Io(io::ErrorKind::UnexpectedEof.into()))
                };
            }
        }
    }
}

/// Both ends of one channel's socket.
pub(super) struct DaemonWebSocket<S> {
    pub(super) reader: WebSocketReader<S>,
    pub(super) writer: Arc<WebSocketWriter>,
}

impl<S: AsyncRead + AsyncWrite + Send + 'static> DaemonWebSocket<S> {
    /// `maximum_message_bytes` bounds every frame and every message the client sends.
    pub(super) fn new(io: S, maximum_message_bytes: usize) -> Self {
        let (read, write) = tokio::io::split(io);
        let writer = WebSocketWriter::new::<WriteHalf<S>>(write);
        let reader = WebSocketReader {
            io: read,
            buffer: Vec::new(),
            maximum_message_bytes,
            writer: writer.clone(),
            peeked: None,
        };
        Self { reader, writer }
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use tokio::io::DuplexStream;

    use super::*;

    const LIMIT: usize = 64;

    /// A frame as a client sends it: masked.
    fn client_frame(first: u8, payload: &[u8]) -> Vec<u8> {
        let key = [0x37, 0xfa, 0x21, 0x3d];
        let mut frame = vec![first];
        match payload.len() {
            length @ 0..=125 => frame.push(0x80 | u8::try_from(length).unwrap()),
            length @ 126..=0xFFFF => {
                frame.push(0x80 | 126);
                frame.extend_from_slice(&u16::try_from(length).unwrap().to_be_bytes());
            }
            length => {
                frame.push(0x80 | 127);
                frame.extend_from_slice(&(length as u64).to_be_bytes());
            }
        }
        frame.extend_from_slice(&key);
        frame.extend(payload.iter().enumerate().map(|(index, byte)| byte ^ key[index % 4]));
        frame
    }

    fn socket() -> (DaemonWebSocket<DuplexStream>, DuplexStream) {
        let (server, client) = tokio::io::duplex(1 << 16);
        (DaemonWebSocket::new(server, LIMIT), client)
    }

    /// The next frame the daemon wrote, as (first byte, payload).
    async fn server_frame(client: &mut DuplexStream) -> (u8, Vec<u8>) {
        let mut head = [0u8; 2];
        tokio::time::timeout(Duration::from_secs(5), client.read_exact(&mut head)).await.unwrap().unwrap();
        assert_eq!(head[1] & 0x80, 0, "the daemon never masks");
        let length = match head[1] {
            126 => usize::from(client.read_u16().await.unwrap()),
            127 => usize::try_from(client.read_u64().await.unwrap()).unwrap(),
            short => usize::from(short),
        };
        let mut payload = vec![0; length];
        client.read_exact(&mut payload).await.unwrap();
        (head[0], payload)
    }

    async fn ended(client: &mut DuplexStream) -> bool {
        let mut rest = Vec::new();
        matches!(tokio::time::timeout(Duration::from_secs(5), client.read_to_end(&mut rest)).await, Ok(Ok(0)))
    }

    #[test]
    fn frames_are_read_whole_once_their_bytes_are_in() {
        let frame = client_frame(0x81, b"hello");
        for cut in 0..frame.len() {
            assert!(matches!(parse_frame(&frame[..cut], LIMIT), Ok(Parsed::NeedMore(_))), "cut at {cut}");
        }
        let Ok(Parsed::Frame(parsed, used)) = parse_frame(&frame, LIMIT) else { panic!("no frame") };
        assert_eq!(used, frame.len());
        assert_eq!(parsed, Frame { fin: true, reserved_bits: 0, opcode: TEXT, payload: b"hello".to_vec() });

        let unmasked = [0x82, 2, 7, 9];
        let Ok(Parsed::Frame(parsed, _)) = parse_frame(&unmasked, LIMIT) else { panic!("no frame") };
        assert_eq!(parsed.payload, vec![7, 9]);
    }

    #[test]
    fn a_frame_over_the_limit_or_a_bad_control_frame_fails_once_its_length_is_known() {
        assert!(matches!(parse_frame(&[0x81, 0x80 | 65], LIMIT), Err(MESSAGE_TOO_LARGE)));
        assert!(matches!(parse_frame(&[0x81, 0x80 | 127, 0x80, 0, 0, 0, 0, 0, 0, 1], LIMIT), Err(MESSAGE_TOO_LARGE)));
        assert!(matches!(parse_frame(&[0x09, 0x80], LIMIT), Err(PROTOCOL_ERROR)));
        assert!(matches!(parse_frame(&[0x89, 0x80 | 126, 0, 126], 1024), Err(PROTOCOL_ERROR)));
        assert!(matches!(parse_frame(&[0x81, 0x80 | 64], LIMIT), Ok(Parsed::NeedMore(70))));
    }

    #[test]
    fn a_close_from_the_client_is_answered_with_1000_unless_it_breaks_the_protocol() {
        assert_eq!(close_reply(&[]), NORMAL_CLOSURE);
        for code in [1000_u16, 1001, 1003, 1007, 1011, 3000, 4999] {
            assert_eq!(close_reply(&code.to_be_bytes()), NORMAL_CLOSURE, "{code}");
        }
        for code in [999_u16, 1004, 1005, 1006, 1012, 2999, 5000] {
            assert_eq!(close_reply(&code.to_be_bytes()), PROTOCOL_ERROR, "{code}");
        }
        assert_eq!(close_reply(&[0x03]), PROTOCOL_ERROR);
        assert_eq!(close_reply(&[0x03, 0xe9, b'b', b'y', b'e']), NORMAL_CLOSURE);
        assert_eq!(close_reply(&[0x03, 0xe8, 0xff]), PROTOCOL_ERROR);
    }

    #[test]
    fn headers_use_the_shortest_length() {
        assert_eq!(frame_header(TEXT, 0).as_ref(), &[0x81, 0]);
        assert_eq!(frame_header(TEXT, 125).as_ref(), &[0x81, 125]);
        assert_eq!(frame_header(BINARY, 126).as_ref(), &[0x82, 126, 0, 126]);
        assert_eq!(frame_header(BINARY, 65_535).as_ref(), &[0x82, 126, 0xff, 0xff]);
        assert_eq!(frame_header(BINARY, 65_536).as_ref(), &[0x82, 127, 0, 0, 0, 0, 0, 1, 0, 0]);
    }

    #[tokio::test]
    async fn a_binary_message_goes_out_as_one_frame_of_its_parts() {
        let (socket, mut client) = socket();
        let parts = vec![Bytes::from_static(b"TRS1"), Bytes::from_static(&[0, 1, 2]), Bytes::new()];
        socket.writer.send_binary(parts).await.unwrap();
        assert_eq!(server_frame(&mut client).await, (0x82, b"TRS1\x00\x01\x02".to_vec()));
        socket.writer.send_binary(vec![Bytes::from(vec![7; 300])]).await.unwrap();
        assert_eq!(server_frame(&mut client).await, (0x82, vec![7; 300]));
    }

    #[tokio::test]
    async fn pings_are_answered_and_fragments_make_one_message() {
        let (mut socket, mut client) = socket();
        let mut bytes = client_frame(0x89, b"are you there");
        bytes.extend(client_frame(0x01, b"hel"));
        bytes.extend(client_frame(0x8A, b"unsolicited"));
        bytes.extend(client_frame(0x80, b"lo"));
        client.write_all(&bytes).await.unwrap();
        assert_eq!(socket.reader.next_message().await.unwrap(), Some(WebSocketMessage::Text("hello".to_owned())));
        assert_eq!(server_frame(&mut client).await, (0x8A, b"are you there".to_vec()));

        socket.writer.send_text("answer").await.unwrap();
        assert_eq!(server_frame(&mut client).await, (0x81, b"answer".to_vec()));
    }

    #[tokio::test]
    async fn the_clients_close_is_answered_and_then_nothing_goes_out() {
        let (mut socket, mut client) = socket();
        let mut going_away = 1001_u16.to_be_bytes().to_vec();
        going_away.extend_from_slice(b"bye");
        client.write_all(&client_frame(0x88, &going_away)).await.unwrap();
        assert_eq!(socket.reader.next_message().await.unwrap(), None);
        assert_eq!(server_frame(&mut client).await, (0x88, 1000_u16.to_be_bytes().to_vec()));
        assert!(ended(&mut client).await, "the writing side is shut after the close");
        assert_eq!(socket.writer.phase(), ClosePhase::Closed);
        assert!(matches!(socket.writer.send_text("late").await, Err(WebSocketError::OutputFinished)));
        socket.writer.close(NORMAL_CLOSURE).await.unwrap();
    }

    #[tokio::test]
    async fn a_close_with_a_code_the_protocol_does_not_allow_is_answered_with_1002() {
        let (mut socket, mut client) = socket();
        client.write_all(&client_frame(0x88, &1005_u16.to_be_bytes())).await.unwrap();
        assert_eq!(socket.reader.next_message().await.unwrap(), None);
        assert_eq!(server_frame(&mut client).await, (0x88, 1002_u16.to_be_bytes().to_vec()));
    }

    #[tokio::test]
    async fn a_reserved_opcode_gets_a_1002_close_and_the_daemon_waits_for_the_clients() {
        let (mut socket, mut client) = socket();
        let mut bytes = client_frame(0x83, b"?");
        bytes.extend(client_frame(0x88, &1000_u16.to_be_bytes()));
        client.write_all(&bytes).await.unwrap();
        assert_eq!(socket.reader.next_message().await.unwrap(), None);
        assert_eq!(server_frame(&mut client).await, (0x88, 1002_u16.to_be_bytes().to_vec()));
        assert_eq!(socket.writer.phase(), ClosePhase::Closed);
        assert!(ended(&mut client).await);
    }

    #[tokio::test]
    async fn reserved_bits_on_a_data_frame_get_a_1002_close() {
        let (mut socket, mut client) = socket();
        client.write_all(&client_frame(0xC1, b"compressed?")).await.unwrap();
        client.write_all(&client_frame(0x88, &[])).await.unwrap();
        assert_eq!(socket.reader.next_message().await.unwrap(), None);
        assert_eq!(server_frame(&mut client).await, (0x88, 1002_u16.to_be_bytes().to_vec()));
    }

    #[tokio::test]
    async fn a_frame_over_the_limit_fails_the_connection_with_1009() {
        let (mut socket, mut client) = socket();
        client.write_all(&client_frame(0x82, &[0; LIMIT + 1])).await.unwrap();
        assert!(matches!(socket.reader.next_message().await, Err(WebSocketError::Frame(MESSAGE_TOO_LARGE))));
        assert_eq!(server_frame(&mut client).await, (0x88, 1009_u16.to_be_bytes().to_vec()));
        assert!(ended(&mut client).await);
        assert!(matches!(socket.writer.close(NORMAL_CLOSURE).await, Err(WebSocketError::OutputFinished)));
    }

    #[tokio::test]
    async fn a_fragmented_control_frame_fails_the_connection_with_1002() {
        let (mut socket, mut client) = socket();
        client.write_all(&client_frame(0x09, b"half a ping")).await.unwrap();
        assert!(matches!(socket.reader.next_message().await, Err(WebSocketError::Frame(PROTOCOL_ERROR))));
        assert_eq!(server_frame(&mut client).await, (0x88, 1002_u16.to_be_bytes().to_vec()));
    }

    #[tokio::test]
    async fn a_message_that_breaks_the_protocol_is_the_handlers_error() {
        let cases: [(Vec<u8>, u16); 4] = [
            (client_frame(0x80, b"orphan"), PROTOCOL_ERROR),
            ([client_frame(0x01, b"a"), client_frame(0x81, b"b")].concat(), PROTOCOL_ERROR),
            ([client_frame(0x02, &[0; 40]), client_frame(0x80, &[0; 40])].concat(), MESSAGE_TOO_LARGE),
            (client_frame(0x81, &[0xff, 0xfe]), DATA_INCONSISTENT_WITH_MESSAGE),
        ];
        for (bytes, code) in cases {
            let (mut socket, mut client) = socket();
            client.write_all(&bytes).await.unwrap();
            match socket.reader.next_message().await {
                Err(WebSocketError::Message(refused)) => assert_eq!(refused, code),
                other => panic!("expected a message error, got {other:?}"),
            }
            assert_eq!(socket.writer.phase(), ClosePhase::Open, "the handler closes");
        }
    }

    #[tokio::test]
    async fn a_read_that_is_dropped_halfway_loses_no_bytes() {
        let (mut socket, mut client) = socket();
        let frame = client_frame(0x81, b"split");
        client.write_all(&frame[..3]).await.unwrap();
        let reading = tokio::time::timeout(Duration::from_millis(50), socket.reader.next_message()).await;
        assert!(reading.is_err(), "the frame is incomplete");
        client.write_all(&frame[3..]).await.unwrap();
        assert_eq!(socket.reader.next_message().await.unwrap(), Some(WebSocketMessage::Text("split".to_owned())));
    }

    #[tokio::test]
    async fn the_daemons_close_waits_for_the_clients_and_ends_the_handshake() {
        let (mut socket, mut client) = socket();
        socket.writer.close(NORMAL_CLOSURE).await.unwrap();
        assert_eq!(socket.writer.phase(), ClosePhase::Closing);
        assert_eq!(server_frame(&mut client).await, (0x88, 1000_u16.to_be_bytes().to_vec()));
        let mut bytes = client_frame(0x81, b"still talking");
        bytes.extend(client_frame(0x88, &1000_u16.to_be_bytes()));
        client.write_all(&bytes).await.unwrap();
        socket.reader.finish_closing().await;
        assert_eq!(socket.writer.phase(), ClosePhase::Closed);
        assert!(ended(&mut client).await, "no answer to a close that answers the daemon's");
    }
}
