//! Starting, stopping, restarting and deleting virtual devices, one operation per device at a time.

use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex};

use tokio::sync::watch;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::DeviceDescriptor;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DeviceStartResult {
    pub device: DeviceDescriptor,
    pub already_started: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DeviceStopResult {
    pub device: DeviceDescriptor,
    pub already_stopped: bool,
}

/// A virtual device removed from the host by its adapter.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DeviceDeleteResult {
    pub device_id: DeviceId,
    /// True when the device was started and had to be stopped before it was deleted.
    pub was_running: bool,
}

/// A device restarted by its adapter: the guest boots again, so every Session generation from the
/// previous boot is gone and `device.boot_identity` names the new boot.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DeviceRestartResult {
    pub device: DeviceDescriptor,
    /// True when the device was stopped before the restart: it was only started, not rebooted.
    pub was_stopped: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OperationKind {
    Start,
    Stop,
    Restart,
    Delete,
}

#[derive(Clone)]
enum OperationResult {
    Started(DeviceStartResult),
    Stopped(DeviceStopResult),
    Restarted(DeviceRestartResult),
    Deleted(DeviceDeleteResult),
}

type Outcome = watch::Receiver<Option<TrailResult<OperationResult>>>;

struct InFlight {
    kind: OperationKind,
    outcome: Outcome,
}

/// Joins a second request for the operation already running on a device, and makes a different one
/// wait for it. The operation runs in its own task: a caller that goes away does not stop it halfway.
#[derive(Default, Clone)]
pub struct DeviceLifecycleCoordinator {
    in_flight: Arc<Mutex<HashMap<DeviceId, InFlight>>>,
}

fn mismatched() -> TrailError {
    TrailError::new(
        TrailErrorCode::Internal,
        "Device lifecycle coordinator returned a mismatched result.",
    )
}

macro_rules! operation {
    ($name:ident, $kind:ident, $variant:ident, $result:ty) => {
        pub async fn $name(
            &self,
            device_id: DeviceId,
            operation: impl Future<Output = TrailResult<$result>> + Send + 'static,
        ) -> TrailResult<$result> {
            let wrapped = async move { operation.await.map(OperationResult::$variant) };
            match self
                .perform(device_id, OperationKind::$kind, wrapped)
                .await?
            {
                OperationResult::$variant(result) => Ok(result),
                _ => Err(mismatched()),
            }
        }
    };
}

impl DeviceLifecycleCoordinator {
    pub fn new() -> Self {
        Self::default()
    }

    operation!(start, Start, Started, DeviceStartResult);
    operation!(stop, Stop, Stopped, DeviceStopResult);
    operation!(restart, Restart, Restarted, DeviceRestartResult);
    operation!(delete, Delete, Deleted, DeviceDeleteResult);

    async fn perform(
        &self,
        device_id: DeviceId,
        kind: OperationKind,
        operation: impl Future<Output = TrailResult<OperationResult>> + Send + 'static,
    ) -> TrailResult<OperationResult> {
        let mut operation = Some(operation);
        loop {
            let (running_kind, outcome) = {
                let mut in_flight = crate::locked(&self.in_flight);
                match in_flight.get(&device_id) {
                    Some(running) => (Some(running.kind), running.outcome.clone()),
                    None => {
                        // Only this arm takes the operation, and it returns below.
                        let Some(operation) = operation.take() else {
                            return Err(mismatched());
                        };
                        let (sender, receiver) = watch::channel(None);
                        in_flight.insert(
                            device_id.clone(),
                            InFlight {
                                kind,
                                outcome: receiver.clone(),
                            },
                        );
                        self.run(device_id.clone(), operation, sender);
                        (None, receiver)
                    }
                }
            };
            let result = finished(outcome).await;
            match running_kind {
                // Its own operation, or the same one already running.
                None => return result,
                Some(running) if running == kind => return result,
                Some(_) => {}
            }
        }
    }
}

impl DeviceLifecycleCoordinator {
    fn run(
        &self,
        device_id: DeviceId,
        operation: impl Future<Output = TrailResult<OperationResult>> + Send + 'static,
        sender: watch::Sender<Option<TrailResult<OperationResult>>>,
    ) {
        let table = self.in_flight.clone();
        let task = tokio::spawn(operation);
        tokio::spawn(async move {
            let result = task.await.unwrap_or_else(|_| {
                Err(TrailError::new(
                    TrailErrorCode::Internal,
                    "The device operation stopped unexpectedly.",
                ))
            });
            // Removed before the result is published: nobody joins a finished one.
            crate::locked(&table).remove(&device_id);
            sender.send_replace(Some(result));
        });
    }
}

async fn finished(mut outcome: Outcome) -> TrailResult<OperationResult> {
    let value = outcome.wait_for(Option::is_some).await;
    match value.ok().and_then(|value| value.clone()) {
        Some(result) => result,
        None => Err(TrailError::new(
            TrailErrorCode::Internal,
            "The device operation stopped unexpectedly.",
        )),
    }
}
