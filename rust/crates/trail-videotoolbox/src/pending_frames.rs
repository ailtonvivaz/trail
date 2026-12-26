//! The frames a compression session accepted and has not answered. A frame is answered once: by
//! whoever removes it first, the encoder's callback, a synchronous rejection or the teardown.

use std::collections::HashMap;
use std::sync::{Mutex, MutexGuard, PoisonError};

use tokio::sync::oneshot;
use trail_android_stream::H264CompressionOutcome;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

/// Where a frame's answer goes.
pub type VideoToolboxCompletion = oneshot::Sender<TrailResult<H264CompressionOutcome>>;

/// An opaque, non-zero number naming a pending frame. It travels through the encoder as a pointer
/// that is never followed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct VideoToolboxPendingToken(usize);

impl VideoToolboxPendingToken {
    pub fn from_raw(raw_value: usize) -> Option<Self> {
        (raw_value > 0).then_some(Self(raw_value))
    }

    pub fn raw_value(self) -> usize {
        self.0
    }
}

struct State {
    next_identifier: usize,
    pending: HashMap<VideoToolboxPendingToken, VideoToolboxCompletion>,
    closed: bool,
}

pub struct VideoToolboxCallbackContext {
    state: Mutex<State>,
}

impl Default for VideoToolboxCallbackContext {
    fn default() -> Self {
        Self { state: Mutex::new(State { next_identifier: 1, pending: HashMap::new(), closed: false }) }
    }
}

impl VideoToolboxCallbackContext {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the map consistent, so a poisoned lock is still usable.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn pending_count(&self) -> usize {
        self.lock().pending.len()
    }

    pub fn is_closed(&self) -> bool {
        self.lock().closed
    }

    pub fn register(&self, completion: VideoToolboxCompletion) -> TrailResult<VideoToolboxPendingToken> {
        let mut state = self.lock();
        if state.closed {
            return Err(closed_session());
        }
        if state.next_identifier == usize::MAX {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The VideoToolbox H.264 pending-frame identifier space was exhausted.",
            ));
        }
        let token = VideoToolboxPendingToken(state.next_identifier);
        state.next_identifier += 1;
        state.pending.insert(token, completion);
        Ok(token)
    }

    /// Removes the frame before building its answer, so a late or duplicate callback cannot copy the
    /// same sample twice. `false` when the frame was already answered.
    pub fn resolve(
        &self,
        token: VideoToolboxPendingToken,
        make_result: impl FnOnce() -> TrailResult<H264CompressionOutcome>,
    ) -> bool {
        let Some(completion) = self.lock().pending.remove(&token) else { return false };
        // A dropped receiver is an abandoned frame.
        let _ = completion.send(make_result());
        true
    }

    /// Closes the context and answers every pending frame with `error`; returns how many.
    pub fn fail_all(&self, error: &TrailError) -> usize {
        let pending: Vec<_> = {
            let mut state = self.lock();
            state.closed = true;
            state.pending.drain().map(|(_, completion)| completion).collect()
        };
        let count = pending.len();
        for completion in pending {
            // A dropped receiver is an abandoned frame.
            let _ = completion.send(Err(error.clone()));
        }
        count
    }
}

pub(crate) fn closed_session() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The VideoToolbox compression session is closed.")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(
        context: &VideoToolboxCallbackContext,
    ) -> (VideoToolboxPendingToken, oneshot::Receiver<TrailResult<H264CompressionOutcome>>) {
        let (completion, answer) = oneshot::channel();
        (context.register(completion).unwrap(), answer)
    }

    #[test]
    fn answers_a_synchronously_rejected_frame_once() {
        let context = VideoToolboxCallbackContext::default();
        let (token, mut answer) = frame(&context);
        let rejection = TrailError::new(TrailErrorCode::HostTransportUnavailable, "Simulated synchronous rejection.");

        assert_eq!(context.pending_count(), 1);
        assert!(context.resolve(token, || Err(rejection.clone())));
        assert!(!context.resolve(token, || unreachable!("a second answer is never built")));

        assert_eq!(context.pending_count(), 0);
        assert_eq!(answer.try_recv().unwrap(), Err(rejection));
    }

    #[test]
    fn fails_every_pending_frame_once_and_ignores_late_callbacks() {
        let context = VideoToolboxCallbackContext::default();
        let (first, mut first_answer) = frame(&context);
        let (_, mut second_answer) = frame(&context);
        let cancellation = TrailError::new(TrailErrorCode::Cancelled, "Simulated invalidation.");

        assert_eq!(context.fail_all(&cancellation), 2);
        assert!(context.is_closed());
        assert_eq!(context.pending_count(), 0);
        assert!(!context.resolve(first, || Ok(H264CompressionOutcome::Dropped)));
        assert_eq!(context.fail_all(&cancellation), 0);
        assert_eq!(context.register(oneshot::channel().0).unwrap_err().code, TrailErrorCode::Cancelled);

        assert_eq!(first_answer.try_recv().unwrap(), Err(cancellation.clone()));
        assert_eq!(second_answer.try_recv().unwrap(), Err(cancellation));
    }
}
