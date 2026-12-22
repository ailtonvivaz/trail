//! What a long Trail operation is doing now, for whoever shows it: the CLI's spinner, the MCP server's
//! `notifications/progress`. One source, so every surface says the same.

use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use futures_util::future::BoxFuture;
use tokio::time::Instant;
use trail_base::{OnDrop, OwnedTask};

#[derive(Debug, Clone, PartialEq)]
pub struct TrailProgressUpdate {
    /// The current stage in plain words ("Starting the device", "Installing the app").
    pub stage: String,
    /// Seconds since the operation began; strictly increasing across updates.
    pub elapsed_seconds: f64,
    /// When the stage has a known bound (a wait's timeout), the elapsed seconds at which it ends.
    pub total_seconds: Option<f64>,
}

type Emit = Box<dyn Fn(TrailProgressUpdate) -> BoxFuture<'static, ()> + Send + Sync>;

struct Stage {
    stage: String,
    total_seconds: Option<f64>,
}

struct State {
    stages: Vec<Stage>,
    last_elapsed: f64,
    ticker: Option<OwnedTask<()>>,
}

struct Shared {
    emit: Emit,
    heartbeat: Duration,
    started_at: Instant,
    state: Mutex<State>,
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn elapsed(&self) -> f64 {
        self.started_at.elapsed().as_secs_f64()
    }

    async fn send(&self) {
        let update = {
            let mut state = self.state();
            // Progress must grow on every notification, even two in the same instant.
            let elapsed = self.elapsed().max(state.last_elapsed + 0.001);
            let Some(current) = state.stages.last() else { return };
            let update = TrailProgressUpdate {
                stage: current.stage.clone(),
                elapsed_seconds: elapsed,
                total_seconds: current.total_seconds.map(|total| total.max(elapsed)),
            };
            state.last_elapsed = elapsed;
            update
        };
        (self.emit)(update).await;
    }

    /// Removes the newest stage, stopping the heartbeat with the last one.
    fn remove_stage(&self) {
        let mut state = self.state();
        state.stages.pop();
        if state.stages.is_empty() {
            state.ticker = None;
        }
    }
}

/// Receives the stages of one operation and repeats the current one on a heartbeat, so a caller that
/// only waits (an agent behind an idle timeout) sees the operation is alive.
#[derive(Clone)]
pub struct TrailProgressReporter(Arc<Shared>);

impl TrailProgressReporter {
    pub const HEARTBEAT: Duration = Duration::from_secs(5);

    pub fn new<F, Fut>(heartbeat: Duration, emit: F) -> Self
    where
        F: Fn(TrailProgressUpdate) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        Self(Arc::new(Shared {
            emit: Box::new(move |update| Box::pin(emit(update))),
            heartbeat,
            started_at: Instant::now(),
            state: Mutex::new(State { stages: Vec::new(), last_elapsed: -1.0, ticker: None }),
        }))
    }

    async fn push(&self, stage: &str, total_seconds: Option<f64>) {
        let elapsed = self.0.elapsed();
        {
            let mut state = self.0.state();
            state
                .stages
                .push(Stage { stage: stage.to_owned(), total_seconds: total_seconds.map(|total| elapsed + total) });
            if state.ticker.is_none() {
                let shared = Arc::downgrade(&self.0);
                let heartbeat = self.0.heartbeat;
                state.ticker = Some(OwnedTask::spawn(async move {
                    loop {
                        tokio::time::sleep(heartbeat).await;
                        let Some(shared) = shared.upgrade() else { return };
                        shared.send().await;
                    }
                }));
            }
        }
        self.0.send().await;
    }

    async fn rename(&self, stage: &str) {
        {
            let mut state = self.0.state();
            match state.stages.last_mut() {
                Some(current) if current.stage != stage => current.stage = stage.to_owned(),
                _ => return,
            }
        }
        self.0.send().await;
    }
}

tokio::task_local! {
    static REPORTER: TrailProgressReporter;
}

/// The progress of the operation running in this task, if anyone asked for it. It does not cross
/// `tokio::spawn`.
pub struct TrailProgress;

impl TrailProgress {
    pub fn reporter() -> Option<TrailProgressReporter> {
        REPORTER.try_with(Clone::clone).ok()
    }

    /// Runs `operation` with `reporter` receiving its stages, starting with `stage`.
    pub async fn reporting<F: Future>(reporter: TrailProgressReporter, stage: &str, operation: F) -> F::Output {
        REPORTER.scope(reporter, Self::stage(stage, None, operation)).await
    }

    /// Runs `operation` as a stage of the current operation. Without a reporter it only runs it.
    pub async fn stage<F: Future>(stage: &str, total_seconds: Option<f64>, operation: F) -> F::Output {
        let Some(reporter) = Self::reporter() else { return operation.await };
        reporter.push(stage, total_seconds).await;
        // A dropped operation still leaves its stage.
        let leave = {
            let shared = reporter.0.clone();
            OnDrop::new(move || shared.remove_stage())
        };
        let value = operation.await;
        drop(leave);
        reporter.0.send().await;
        value
    }

    /// Renames the current stage (a phase the daemon reported inside it).
    pub async fn note(stage: &str) {
        if let Some(reporter) = Self::reporter() {
            reporter.rename(stage).await;
        }
    }
}
