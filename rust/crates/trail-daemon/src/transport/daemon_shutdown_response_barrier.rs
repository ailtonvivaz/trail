//! The shutdown a client asks for begins at once, but the listener stops only after the `202`
//! answering it has been written: the barrier holds the shutdown until both have happened.

use std::sync::Mutex;

use futures_util::future::{BoxFuture, Shared};
use trail_daemon_application::DaemonShutdownResult;

use crate::locking::locked;

/// The daemon's shutdown, begun once: every holder awaits the same result.
pub type DaemonShutdownTask = Shared<BoxFuture<'static, DaemonShutdownResult>>;

#[derive(Default)]
struct BarrierState {
    shutdown_task: Option<DaemonShutdownTask>,
    response_finished: bool,
    emitted: bool,
}

pub struct DaemonShutdownResponseBarrier {
    emit: Box<dyn Fn(DaemonShutdownTask) + Send + Sync>,
    state: Mutex<BarrierState>,
}

impl DaemonShutdownResponseBarrier {
    pub fn new(emit: impl Fn(DaemonShutdownTask) + Send + Sync + 'static) -> Self {
        Self { emit: Box::new(emit), state: Mutex::new(BarrierState::default()) }
    }

    /// The shutdown the handler began; only the first one counts.
    pub fn register(&self, task: DaemonShutdownTask) {
        let mut state = locked(&self.state);
        if state.shutdown_task.is_none() {
            state.shutdown_task = Some(task);
        }
        self.emit_if_ready(state);
    }

    pub fn response_did_finish(&self) {
        let mut state = locked(&self.state);
        state.response_finished = true;
        self.emit_if_ready(state);
    }

    fn emit_if_ready(&self, mut state: std::sync::MutexGuard<'_, BarrierState>) {
        if state.emitted || !state.response_finished {
            return;
        }
        let Some(task) = state.shutdown_task.clone() else { return };
        state.emitted = true;
        drop(state);
        (self.emit)(task);
    }
}

/// Which response releases the barrier once written: `202` to `POST /v0/daemon/shutdown`.
pub struct DaemonShutdownResponseMiddleware;

impl DaemonShutdownResponseMiddleware {
    pub const SHUTDOWN_PATH: &'static str = "/v0/daemon/shutdown";

    pub fn applies(method: &str, path: &str, status: u16) -> bool {
        method == "POST" && path == Self::SHUTDOWN_PATH && status == 202
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use futures_util::FutureExt;
    use trail_runtime::RuntimeShutdownReport;

    use super::*;

    #[tokio::test]
    async fn listener_teardown_waits_for_the_accepted_response_and_emits_once() {
        let recorded: Arc<Mutex<Vec<DaemonShutdownTask>>> = Arc::new(Mutex::new(Vec::new()));
        let recorder = recorded.clone();
        let barrier = DaemonShutdownResponseBarrier::new(move |task| recorder.lock().unwrap().push(task));
        let result = DaemonShutdownResult {
            daemon_boot_id: "boot-response-barrier".to_owned(),
            runtime_report: RuntimeShutdownReport { cleanup_failures: Vec::new() },
        };
        barrier.register(futures_util::future::ready(result).boxed().shared());
        assert_eq!(recorded.lock().unwrap().len(), 0);
        barrier.response_did_finish();
        barrier.response_did_finish();
        let tasks: Vec<DaemonShutdownTask> = recorded.lock().unwrap().clone();
        assert_eq!(tasks.len(), 1);
        let mut boot_ids = Vec::new();
        for task in tasks {
            boot_ids.push(task.await.daemon_boot_id);
        }
        assert_eq!(boot_ids, vec!["boot-response-barrier".to_owned()]);
    }
}
