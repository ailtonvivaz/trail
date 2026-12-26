//! Where video exports run: a few at a time, each on a thread of its own; the others wait in line.
//! The media frameworks hold the thread that asks for the next picture until it is decoded, so
//! none of that work runs on the async runtime's threads.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock};

use tokio::sync::{OwnedSemaphorePermit, Semaphore, oneshot};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

const LIMIT: usize = 4;

static EXPORTS: LazyLock<VideoExportSlots> = LazyLock::new(|| VideoExportSlots::new(LIMIT));

/// Tells the work on a thread that nobody waits for it any more.
#[derive(Debug, Clone, Default)]
pub struct Cancellation(Arc<AtomicBool>);

impl Cancellation {
    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }

    fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }
}

struct CancelOnDrop(Cancellation);

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

/// The exports that may run at once, and the line of those waiting, first come first served.
pub struct VideoExportSlots {
    free: Arc<Semaphore>,
    waiting: AtomicUsize,
}

struct Waiting<'a>(&'a AtomicUsize);

impl Drop for Waiting<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

impl VideoExportSlots {
    pub fn new(limit: usize) -> Self {
        Self { free: Arc::new(Semaphore::new(limit)), waiting: AtomicUsize::new(0) }
    }

    /// How many wait for a turn.
    pub fn waiting(&self) -> usize {
        self.waiting.load(Ordering::SeqCst)
    }

    /// A turn, given back when dropped. Dropping the future leaves the line.
    pub async fn take(&self) -> TrailResult<OwnedSemaphorePermit> {
        if let Ok(turn) = self.free.clone().try_acquire_owned() {
            return Ok(turn);
        }
        self.waiting.fetch_add(1, Ordering::SeqCst);
        let _waiting = Waiting(&self.waiting);
        self.free
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The video export queue is closed."))
    }
}

/// Runs `work` on a thread of its own. Dropping the future asks the work to stop.
pub async fn on_own_thread<T: Send + 'static>(
    work: impl FnOnce(Cancellation) -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    spawn(None, work).await
}

/// `work` on its own thread once one of the export turns is free.
pub async fn run<T: Send + 'static>(
    work: impl FnOnce(Cancellation) -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    run_in(&EXPORTS, work).await
}

pub async fn run_in<T: Send + 'static>(
    slots: &VideoExportSlots,
    work: impl FnOnce(Cancellation) -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    let turn = slots.take().await?;
    spawn(Some(turn), work).await
}

async fn spawn<T: Send + 'static>(
    turn: Option<OwnedSemaphorePermit>,
    work: impl FnOnce(Cancellation) -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    let cancellation = Cancellation::default();
    let asked = CancelOnDrop(cancellation.clone());
    let (finished, result) = oneshot::channel();
    let ended = || TrailError::new(TrailErrorCode::Internal, "The video work ended without a result.");
    std::thread::Builder::new()
        .name("trail-video-export".to_owned())
        .spawn(move || {
            // The turn is held until the work really ends, a cancelled one included.
            let outcome = work(cancellation);
            drop(turn);
            // The receiver is gone only when the caller stopped waiting.
            let _ = finished.send(outcome);
        })
        .map_err(|_| ended())?;
    let outcome = result.await.map_err(|_| ended())?;
    drop(asked);
    outcome
}
