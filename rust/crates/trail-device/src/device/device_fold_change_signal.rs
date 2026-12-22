//! Telling an observer that the fold may have changed.

use async_trait::async_trait;
use trail_base::{Buffering, EventSender, EventStream, TrailResult, event_stream};

use crate::DeviceFoldConnection;

/// A fold connection that can tell when its fold may have changed (hinge, lit panel or physical
/// orientation), so an observer re-reads it on a platform signal instead of on a blind timer.
///
/// Optional: a fold connection without it is observed on the safety interval alone. A signal carries
/// no value, only "read again"; it may fire for a change the read does not show (the reader drops
/// equal values), and should not miss one it can see. It must not cost a device round trip per
/// signal.
#[async_trait]
pub trait DeviceFoldChangeObserving: DeviceFoldConnection {
    /// Signals until the stream is dropped, which releases whatever the connection holds for it. It
    /// ends by itself when the platform source or the Session goes away. Fails
    /// `capability_unavailable` on a device with no fold.
    async fn fold_changes(&self) -> TrailResult<EventStream<()>>;
}

/// Fan-out of "the fold may have changed" to every open `fold_changes()` stream of a fold
/// controller. Each stream keeps only the newest pending signal: a burst while nobody reads is one
/// signal. `finish_all` ends every stream (the controller closed).
#[derive(Default)]
pub struct DeviceFoldChangeSubscribers {
    senders: Vec<EventSender<()>>,
}

impl DeviceFoldChangeSubscribers {
    pub fn new() -> Self {
        Self::default()
    }

    /// Whether nobody is listening.
    pub fn is_empty(&self) -> bool {
        self.senders.iter().all(EventSender::is_terminated)
    }

    /// Adds a subscriber and returns its stream; dropping the stream removes it.
    pub fn add(&mut self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        self.senders.retain(|sender| !sender.is_terminated());
        self.senders.push(sender);
        stream
    }

    pub fn signal(&self) {
        for sender in &self.senders {
            sender.send(());
        }
    }

    pub fn finish_all(&mut self) {
        for sender in std::mem::take(&mut self.senders) {
            sender.finish();
        }
    }
}
