//! Serializes the bounded native delta window for one exact Session target.
//!
//! CPU and byte-rate observations are computed from two native counter reads. Overlapping reads
//! for the same process can interleave and produce a delta that belongs to neither request, so
//! only identical Session targets queue; different devices, generations and processes stay
//! independent. Dropping a queued caller removes it; dropping the active one drops the provider
//! operation with it and hands the turn on.

use crate::context::DiagnosticsContext;
use crate::performance::PerformanceSampleRequest;
use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard};
use tokio::sync::oneshot;
use trail_base::DeviceId;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum PerformanceSamplingTarget {
    ExplicitProcess(i64),
    Application(String),
    Foreground,
}

/// The exact Session target that owns one finite performance sample.
///
/// The provider instances are namespace-wide values, so device identity alone is not a safe
/// serialization boundary. Including the Session generation and boot identity prevents a sample
/// queued for a retired runtime from sharing state with its replacement.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct PerformanceSamplingScope {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub boot_identity: String,
    pub target: PerformanceSamplingTarget,
}

impl PerformanceSamplingScope {
    pub fn new(context: &dyn DiagnosticsContext, request: &PerformanceSampleRequest) -> Self {
        let target = match (request.process_id, &request.application_id) {
            (Some(process_id), _) => PerformanceSamplingTarget::ExplicitProcess(process_id),
            (None, Some(application_id)) => PerformanceSamplingTarget::Application(application_id.clone()),
            (None, None) => PerformanceSamplingTarget::Foreground,
        };
        Self {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            boot_identity: context.boot_identity().to_owned(),
            target,
        }
    }
}

/// The callers waiting for each busy scope. A scope is present while someone holds its turn.
type Scopes = Arc<Mutex<HashMap<PerformanceSamplingScope, VecDeque<oneshot::Sender<Turn>>>>>;

/// The right to sample one scope. Dropping it hands the turn to the next caller.
struct Turn {
    scopes: Scopes,
    scope: PerformanceSamplingScope,
}

fn lock(scopes: &Scopes) -> MutexGuard<'_, HashMap<PerformanceSamplingScope, VecDeque<oneshot::Sender<Turn>>>> {
    scopes.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

impl Drop for Turn {
    fn drop(&mut self) {
        let next = {
            let mut scopes = lock(&self.scopes);
            let Some(waiters) = scopes.get_mut(&self.scope) else { return };
            let next = std::iter::from_fn(|| waiters.pop_front()).find(|waiter| !waiter.is_closed());
            if next.is_none() {
                scopes.remove(&self.scope);
            }
            next
        };
        if let Some(next) = next {
            // A caller that left just now gives the turn back by dropping it, which passes it on.
            drop(next.send(Turn { scopes: self.scopes.clone(), scope: self.scope.clone() }));
        }
    }
}

#[derive(Default)]
pub struct PerformanceSamplingCoordinator {
    scopes: Scopes,
}

impl PerformanceSamplingCoordinator {
    pub fn new() -> Self {
        Self::default()
    }

    /// Runs `operation` once no other sample of `scope` runs. The operation is not polled before.
    pub async fn sample<Value>(
        &self,
        scope: PerformanceSamplingScope,
        operation: impl Future<Output = Value>,
    ) -> Value {
        let _turn = self.acquire(scope).await;
        operation.await
    }

    async fn acquire(&self, scope: PerformanceSamplingScope) -> Turn {
        loop {
            let waiting = {
                let mut scopes = lock(&self.scopes);
                match scopes.get_mut(&scope) {
                    Some(waiters) => {
                        let (sender, waiting) = oneshot::channel();
                        waiters.push_back(sender);
                        waiting
                    }
                    None => {
                        scopes.insert(scope.clone(), VecDeque::new());
                        return Turn { scopes: self.scopes.clone(), scope };
                    }
                }
            };
            if let Ok(turn) = waiting.await {
                return turn;
            }
        }
    }
}
