//! One connection to the user's sound server, with blocking reads: whoever has one owns a thread.

use std::ffi::CString;
use std::io::{self, BufRead, BufReader, ErrorKind, Read, Write};
use std::os::unix::net::UnixStream;
use std::time::Duration;

use pulseaudio::protocol::{self, Command, CommandReply, ProtocolError};

/// How long the server has to answer, or to finish a message it started.
const REPLY_TIMEOUT: Duration = Duration::from_secs(2);
/// The server only gets the sound it asked for, so its socket has room for it.
const WRITE_TIMEOUT: Duration = Duration::from_millis(200);

/// Whether the user has a sound server to play on.
pub fn is_available() -> bool {
    pulseaudio::socket_path_from_env().is_some()
}

pub(crate) fn connect() -> io::Result<UnixStream> {
    let path = pulseaudio::socket_path_from_env()
        .ok_or_else(|| io::Error::new(ErrorKind::NotFound, "this user has no sound server"))?;
    UnixStream::connect(path)
}

pub(crate) struct Connection {
    reader: BufReader<UnixStream>,
    version: u16,
    sequence: u32,
}

impl Connection {
    pub(crate) fn open(socket: UnixStream) -> Result<Self, ProtocolError> {
        socket.set_read_timeout(Some(REPLY_TIMEOUT))?;
        socket.set_write_timeout(Some(WRITE_TIMEOUT))?;
        // A server without a cookie knows the user by the socket.
        let cookie = pulseaudio::cookie_path_from_env().and_then(|path| std::fs::read(path).ok()).unwrap_or_default();
        let mut connection = Self { reader: BufReader::new(socket), version: protocol::MAX_VERSION, sequence: 0 };
        let auth =
            protocol::AuthParams { version: protocol::MAX_VERSION, supports_shm: false, supports_memfd: false, cookie };
        let reply: protocol::AuthReply = connection.request(&Command::Auth(auth))?;
        connection.version = protocol::MAX_VERSION.min(reply.version);

        let mut properties = protocol::Props::new();
        properties.set(protocol::Prop::ApplicationName, c"Trail");
        if let Ok(process_id) = CString::new(std::process::id().to_string()) {
            properties.set(protocol::Prop::ApplicationProcessId, process_id);
        }
        let _: protocol::SetClientNameReply = connection.request(&Command::SetClientName(properties))?;
        Ok(connection)
    }

    /// The same socket, to write to it or shut it down from another thread.
    pub(crate) fn socket(&self) -> io::Result<UnixStream> {
        self.reader.get_ref().try_clone()
    }

    fn send(&mut self, command: &Command) -> Result<(), ProtocolError> {
        let mut message = Vec::new();
        protocol::encode_command_message(&mut message, self.sequence, command, self.version)?;
        self.sequence += 1;
        Ok(self.reader.get_mut().write_all(&message)?)
    }

    pub(crate) fn request<R: CommandReply>(&mut self, command: &Command) -> Result<R, ProtocolError> {
        self.send(command)?;
        Ok(protocol::read_reply_message(&mut self.reader, self.version)?.1)
    }

    pub(crate) fn subscribe(&mut self, events: protocol::SubscriptionMask) -> Result<(), ProtocolError> {
        self.send(&Command::Subscribe(events))?;
        protocol::read_ack_message(&mut self.reader)?;
        Ok(())
    }

    /// What the server says next; `None` when it says nothing for `wait`.
    pub(crate) fn next(&mut self, wait: Duration) -> Result<Option<Command>, ProtocolError> {
        self.reader.get_ref().set_read_timeout(Some(wait))?;
        // Takes nothing from the buffer, so a wait that ends never leaves half a message read.
        let ended = match self.reader.fill_buf() {
            Ok(bytes) => bytes.is_empty(),
            Err(error) if matches!(error.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => return Ok(None),
            Err(error) if error.kind() == ErrorKind::Interrupted => return Ok(None),
            Err(error) => return Err(error.into()),
        };
        if ended {
            return Err(io::Error::from(ErrorKind::UnexpectedEof).into());
        }
        self.reader.get_ref().set_read_timeout(Some(REPLY_TIMEOUT))?;
        Ok(Some(protocol::read_command_message(&mut self.reader, self.version)?.1))
    }

    /// The next message of a connection that records: what the server says, or the channel and the
    /// sound it sends. Waits for as long as the server is silent, as with a suspended input.
    pub(crate) fn next_or_sound(&mut self) -> Result<Result<Command, (u32, Vec<u8>)>, ProtocolError> {
        self.reader.get_ref().set_read_timeout(None)?;
        let header = protocol::read_descriptor(&mut self.reader)?;
        self.reader.get_ref().set_read_timeout(Some(REPLY_TIMEOUT))?;
        let mut body = Vec::new();
        self.reader.by_ref().take(u64::from(header.length)).read_to_end(&mut body)?;
        if body.len() < header.length as usize {
            return Err(io::Error::from(ErrorKind::UnexpectedEof).into());
        }
        if header.channel != u32::MAX {
            return Ok(Err((header.channel, body)));
        }
        Ok(Ok(Command::read_tag_prefixed(&mut body.as_slice(), self.version)?.1))
    }
}
