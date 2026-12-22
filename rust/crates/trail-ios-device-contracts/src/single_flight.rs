//! One reading at a time, shared by everyone who asks while it runs.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use trail_base::OnDrop;
use trail_logging::{Area, LogValue, Logger};

use crate::IosDeviceServiceFailure;

static LOG: Logger = Logger::new(Area::Ios, "device-reads");

type Reading<V> = Shared<BoxFuture<'static, Result<V, IosDeviceServiceFailure>>>;

struct Flight<V> {
    id: u64,
    epoch: u64,
    reading: Reading<V>,
}

struct State<V> {
    current: Option<Flight<V>>,
    next_id: u64,
    joined_callers: usize,
}

fn lock<V>(state: &Mutex<State<V>>) -> MutexGuard<'_, State<V>> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A caller that arrives while a reading runs waits for that one instead of starting another. The
/// reading runs in its own task, so a caller that is cancelled does not cancel it for the others.
pub struct IosDeviceSingleFlight<V> {
    state: Arc<Mutex<State<V>>>,
}

impl<V: Clone + Send + Sync + 'static> Default for IosDeviceSingleFlight<V> {
    fn default() -> Self {
        Self::new()
    }
}

impl<V: Clone + Send + Sync + 'static> IosDeviceSingleFlight<V> {
    pub fn new() -> Self {
        Self { state: Arc::new(Mutex::new(State { current: None, next_id: 0, joined_callers: 0 })) }
    }

    /// The value of the running reading of the same `epoch`, or of a new one started with `read`;
    /// the flag is true when the caller shared a reading someone else started. A running reading of
    /// an older epoch keeps running for its own callers, and a new one takes its place. Must be
    /// called inside a Tokio runtime.
    pub async fn run<F>(&self, epoch: u64, read: F) -> Result<(V, bool), IosDeviceServiceFailure>
    where
        F: Future<Output = Result<V, IosDeviceServiceFailure>> + Send + 'static,
    {
        let (reading, joined) = self.join_or_start(epoch, read);
        Ok((reading.await?, joined))
    }

    /// How many callers shared a reading someone else started; for tests.
    pub fn joined_callers_for_testing(&self) -> usize {
        lock(&self.state).joined_callers
    }

    fn join_or_start<F>(&self, epoch: u64, read: F) -> (Reading<V>, bool)
    where
        F: Future<Output = Result<V, IosDeviceServiceFailure>> + Send + 'static,
    {
        let mut state = lock(&self.state);
        if let Some(current) = state.current.as_ref().filter(|current| current.epoch == epoch) {
            let reading = current.reading.clone();
            state.joined_callers += 1;
            return (reading, true);
        }
        state.next_id = state.next_id.wrapping_add(1);
        let id = state.next_id;
        let owner = Arc::downgrade(&self.state);
        // Spawned while the lock is held, so the task cannot finish before its flight is recorded.
        let task = tokio::spawn(async move {
            let _finished = OnDrop::new(move || {
                if let Some(state) = owner.upgrade() {
                    let mut state = lock(&state);
                    if state.current.as_ref().is_some_and(|current| current.id == id) {
                        state.current = None;
                    }
                }
            });
            read.await
        });
        let reading: Reading<V> = async move {
            task.await.unwrap_or_else(|error| {
                LOG.debug(
                    "device table reading did not finish",
                    &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
                );
                Err(IosDeviceServiceFailure::Other("The device reading ended unexpectedly.".into()))
            })
        }
        .boxed()
        .shared();
        state.current = Some(Flight { id, epoch, reading: reading.clone() });
        (reading, false)
    }
}
