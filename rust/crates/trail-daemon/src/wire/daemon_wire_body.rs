//! The body of every response the daemon writes.

use std::convert::Infallible;
use std::pin::Pin;
use std::task::{Context, Poll, ready};

use hyper::body::{Body, Bytes, Frame, SizeHint};
use tokio::io::{AsyncRead, ReadBuf};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "response-body");

/// What one read of a file puts in memory.
const FILE_PIECE: usize = 64 * 1024;

/// A response the daemon writes.
pub type DaemonWireResponse = hyper::Response<DaemonWireBody>;

/// The rest of a file still to send.
struct FileRest {
    file: tokio::fs::File,
    remaining: u64,
}

/// A whole body known up front, or a file sent a piece at a time. `on_finish` runs once the body has been handed to the connection,
/// or when the connection drops it unsent.
#[derive(Default)]
pub struct DaemonWireBody {
    data: Option<Bytes>,
    file: Option<FileRest>,
    /// The body does not declare its length, so it goes out chunked.
    undeclared_length: bool,
    on_finish: Option<Box<dyn FnOnce() + Send + Sync>>,
}

impl DaemonWireBody {
    pub fn empty() -> Self {
        Self::default()
    }

    /// No body, written as a chunked body that ends at once rather than a zero length.
    pub fn empty_of_undeclared_length() -> Self {
        Self { data: None, file: None, undeclared_length: true, on_finish: None }
    }

    pub fn from_bytes(data: impl Into<Bytes>) -> Self {
        let data = data.into();
        Self { data: (!data.is_empty()).then_some(data), file: None, undeclared_length: false, on_finish: None }
    }

    /// The first `length` bytes of `file`. When the file ends or fails before that, the connection
    /// closes with the body incomplete, so the client never takes it for whole.
    pub fn from_file(file: tokio::fs::File, length: u64) -> Self {
        let file = (length > 0).then_some(FileRest { file, remaining: length });
        Self { data: None, file, undeclared_length: false, on_finish: None }
    }

    #[must_use]
    pub fn on_finish(mut self, finish: impl FnOnce() + Send + Sync + 'static) -> Self {
        self.on_finish = Some(Box::new(finish));
        self
    }

    fn finish(&mut self) {
        if let Some(finish) = self.on_finish.take() {
            finish();
        }
    }
}

impl Body for DaemonWireBody {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Result<Frame<Bytes>, Infallible>>> {
        let body = self.get_mut();
        if let Some(data) = body.data.take() {
            return Poll::Ready(Some(Ok(Frame::data(data))));
        }
        if let Some(rest) = &mut body.file {
            let mut piece = vec![0; usize::try_from(rest.remaining).unwrap_or(FILE_PIECE).min(FILE_PIECE)];
            let mut buffer = ReadBuf::new(&mut piece);
            let read = ready!(Pin::new(&mut rest.file).poll_read(context, &mut buffer));
            let count = buffer.filled().len();
            if let Err(error) = read {
                LOG.debug("File response interrupted", &[("error.type", LogValue::error(&error))]);
            } else if count > 0 {
                piece.truncate(count);
                rest.remaining -= count as u64;
                if rest.remaining == 0 {
                    body.file = None;
                }
                return Poll::Ready(Some(Ok(Frame::data(piece.into()))));
            }
        }
        body.finish();
        Poll::Ready(None)
    }

    fn is_end_stream(&self) -> bool {
        self.data.is_none() && self.file.is_none() && !self.undeclared_length
    }

    fn size_hint(&self) -> SizeHint {
        if self.undeclared_length {
            return SizeHint::default();
        }
        let data = self.data.as_ref().map_or(0, |data| data.len() as u64);
        SizeHint::with_exact(data + self.file.as_ref().map_or(0, |rest| rest.remaining))
    }
}

impl Drop for DaemonWireBody {
    fn drop(&mut self) {
        self.finish();
    }
}
