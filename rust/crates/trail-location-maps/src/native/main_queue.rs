//! One asynchronous framework call on the main queue, cancelled when its future is dropped.

use std::sync::{Arc, Mutex, PoisonError};

use dispatch2::DispatchQueue;
use tokio::sync::oneshot;
use trail_ios_toolchain::native::pooled;
use trail_location::LocationGeoError;

/// Cancels a started request. It holds the request's object.
pub(super) type Cancel = Box<dyn FnOnce()>;

/// The answer of a call, taken by whichever answers first.
pub(super) struct Completion<Value>(Mutex<Option<oneshot::Sender<Result<Value, LocationGeoError>>>>);

impl<Value> Completion<Value> {
    pub(super) fn finish(&self, result: Result<Value, LocationGeoError>) {
        if let Some(sender) = self.0.lock().unwrap_or_else(PoisonError::into_inner).take() {
            // A dropped receiver means the caller gave up.
            let _ = sender.send(result);
        }
    }

    fn abandoned(&self) -> bool {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).as_ref().is_some_and(oneshot::Sender::is_closed)
    }
}

struct MainQueueOnly(Cancel);

// SAFETY: the closure is created, called and dropped only inside blocks of the serial main queue.
// The one owner outside them, `Release`, never lets the last reference go elsewhere: it hands its
// slot to the main queue, behind the block that fills it.
unsafe impl Send for MainQueueOnly {}

type Slot = Arc<Mutex<Option<MainQueueOnly>>>;

/// Releases the request on the main queue, cancelling it first unless it was answered.
struct Release {
    slot: Slot,
    answered: bool,
}

impl Drop for Release {
    fn drop(&mut self) {
        let slot = self.slot.clone();
        let answered = self.answered;
        DispatchQueue::main().exec_async(move || {
            pooled(|| {
                let held = slot.lock().unwrap_or_else(PoisonError::into_inner).take();
                if let Some(MainQueueOnly(cancel)) = held
                    && !answered
                {
                    cancel();
                }
            });
        });
    }
}

/// Runs `start` on the main queue and waits for it, or for a block it left behind, to finish the
/// completion. The process must serve its main queue.
pub(super) async fn call<Value: Send + 'static>(
    start: impl FnOnce(Arc<Completion<Value>>) -> Option<Cancel> + Send + 'static,
) -> Result<Value, LocationGeoError> {
    let (sender, receiver) = oneshot::channel();
    let completion = Arc::new(Completion(Mutex::new(Some(sender))));
    let slot = Slot::default();
    let started = slot.clone();
    DispatchQueue::main().exec_async(move || {
        if completion.abandoned() {
            return;
        }
        pooled(|| {
            let cancel = start(completion);
            *started.lock().unwrap_or_else(PoisonError::into_inner) = cancel.map(MainQueueOnly);
        });
    });
    // Declared after the dispatch above, so its block is queued behind the one that starts.
    let mut release = Release { slot, answered: false };
    let answer = receiver.await;
    release.answered = true;
    answer.unwrap_or_else(|_| {
        Err(LocationGeoError::Unavailable { reason: "MapKit dropped the request without an answer.".to_owned() })
    })
}
