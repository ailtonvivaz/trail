//! Runs one stage of daemon shutdown under a deadline.

use std::future::Future;
use std::time::Duration;

use trail_base::SharedClock;
use trail_logging::{LogValue, Logger};

/// A stage awaits closes the daemon does not fully control (stream and hold teardown, capture
/// controllers, the Runtime). One that never resumes must not keep an accepted shutdown, and so
/// the process, alive: past the deadline the stage is abandoned, logged with its name, and
/// shutdown moves on.
pub struct DaemonShutdownStage;

impl DaemonShutdownStage {
    /// `None` when the deadline passed. The abandoned operation keeps its own task.
    pub async fn run<T: Send + 'static>(
        stage: &str,
        timeout: Duration,
        clock: &SharedClock,
        logger: &Logger,
        operation: impl Future<Output = T> + Send + 'static,
    ) -> Option<T> {
        let started = clock.now();
        let task = tokio::spawn(operation);
        let outcome = tokio::select! {
            biased;
            finished = task => match finished {
                Ok(value) => Some(value),
                Err(error) => {
                    logger.error(
                        "Daemon shutdown stage failed; continuing without it",
                        &[("stage", LogValue::private(stage)), ("cause", LogValue::private(error))],
                    );
                    return None;
                }
            },
            () = clock.sleep_for(timeout) => None,
        };
        if outcome.is_none() {
            logger.error(
                "Daemon shutdown stage exceeded its deadline; continuing without it",
                &[("stage", LogValue::private(stage)), ("timeout", LogValue::public(timeout.as_secs()))],
            );
        } else {
            let elapsed = Duration::from_nanos(clock.now().saturating_sub(started));
            logger.debug(
                "Daemon shutdown stage finished",
                &[("stage", LogValue::private(stage)), ("elapsed", LogValue::public(elapsed.as_millis()))],
            );
        }
        outcome
    }
}
