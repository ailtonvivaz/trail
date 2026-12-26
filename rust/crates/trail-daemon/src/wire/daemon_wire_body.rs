//! The body of every response the daemon writes.

use std::convert::Infallible;
use std::pin::Pin;
use std::task::{Context, Poll};

use hyper::body::{Body, Bytes, Frame, SizeHint};

/// A response the daemon writes.
pub type DaemonWireResponse = hyper::Response<DaemonWireBody>;

/// A whole body known up front. `on_finish` runs once the body has been handed to the connection,
/// or when the connection drops it unsent.
#[derive(Default)]
pub struct DaemonWireBody {
    data: Option<Bytes>,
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
        Self { data: None, undeclared_length: true, on_finish: None }
    }

    pub fn from_bytes(data: impl Into<Bytes>) -> Self {
        let data = data.into();
        Self { data: (!data.is_empty()).then_some(data), undeclared_length: false, on_finish: None }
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

    fn poll_frame(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<Option<Result<Frame<Bytes>, Infallible>>> {
        let body = self.get_mut();
        if let Some(data) = body.data.take() {
            return Poll::Ready(Some(Ok(Frame::data(data))));
        }
        body.finish();
        Poll::Ready(None)
    }

    fn is_end_stream(&self) -> bool {
        self.data.is_none() && !self.undeclared_length
    }

    fn size_hint(&self) -> SizeHint {
        if self.undeclared_length {
            return SizeHint::default();
        }
        SizeHint::with_exact(self.data.as_ref().map_or(0, |data| data.len() as u64))
    }
}

impl Drop for DaemonWireBody {
    fn drop(&mut self) {
        self.finish();
    }
}
