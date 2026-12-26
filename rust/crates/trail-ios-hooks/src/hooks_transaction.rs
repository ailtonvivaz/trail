//! One device mutation at a time, and putting everything back when it does not finish.

use std::sync::{Arc, PoisonError};

use tokio::sync::OwnedMutexGuard;
use trail_base::run_to_completion;
use trail_logging::LogValue;

use crate::LOG;
use crate::hooks_coordinator::IosSimulatorHooksCoordinator;
use crate::hooks_environment::RemoteState;
use crate::hooks_paths::IosSimulatorHooksPaths;
use crate::hooks_records::LocalSnapshot;

pub(crate) type DeviceTransaction = Arc<OwnedMutexGuard<()>>;

struct Restore {
    coordinator: IosSimulatorHooksCoordinator,
    transaction: DeviceTransaction,
    native_identifier: String,
    paths: IosSimulatorHooksPaths,
    snapshot: LocalSnapshot,
    remote: Option<(RemoteState, &'static str)>,
}

impl Restore {
    async fn run(self) {
        let mut restored = self.snapshot.restore(&self.paths);
        if let Some((state, operation)) = &self.remote
            && !self.coordinator.restore_remote(state, &self.native_identifier).await
        {
            restored = false;
            LOG.debug(
                "iOS hook rollback completed with environment restoration failures",
                &[("device", LogValue::private(&self.native_identifier)), ("operation", LogValue::private(operation))],
            );
        }
        if !restored {
            self.coordinator.forget(&self.native_identifier);
        }
        drop(self.transaction);
    }
}

/// Armed while a mutation runs: a failure, or the caller's future being dropped, puts the hook
/// files and the environment back before the device takes another mutation.
pub(crate) struct Rollback(Option<Restore>);

impl Rollback {
    pub(crate) fn new(
        coordinator: &IosSimulatorHooksCoordinator,
        transaction: &DeviceTransaction,
        native_identifier: &str,
        snapshot: LocalSnapshot,
        remote: Option<(RemoteState, &'static str)>,
    ) -> Self {
        Self(Some(Restore {
            coordinator: coordinator.clone(),
            transaction: transaction.clone(),
            native_identifier: native_identifier.to_owned(),
            paths: coordinator.paths(native_identifier),
            snapshot,
            remote,
        }))
    }

    pub(crate) fn commit(mut self) {
        self.0 = None;
    }

    pub(crate) async fn roll_back(mut self) {
        if let Some(restore) = self.0.take() {
            run_to_completion(restore.run()).await;
        }
    }
}

impl Drop for Rollback {
    fn drop(&mut self) {
        if let Some(restore) = self.0.take() {
            match tokio::runtime::Handle::try_current() {
                Ok(runtime) => {
                    runtime.spawn(restore.run());
                }
                Err(error) => {
                    LOG.debug("An iOS hook rollback had no runtime to run on", &[("cause", LogValue::error(&error))]);
                }
            }
        }
    }
}

impl IosSimulatorHooksCoordinator {
    pub(crate) async fn transaction(&self, native_identifier: &str) -> DeviceTransaction {
        let lock = self
            .transactions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry(native_identifier.to_owned())
            .or_default()
            .clone();
        Arc::new(lock.lock_owned().await)
    }
}
