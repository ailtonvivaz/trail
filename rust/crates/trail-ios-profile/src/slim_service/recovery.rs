//! Undoing the slim boots a previous Trail did not finish.

use trail_device::DeviceObservedState;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use super::SimulatorSlimService;
use crate::{SimulatorLaunchdFailure, SlimJournalEntry, SlimJournalRecovery, SlimJournalRecoveryOutcome};

impl SimulatorSlimService {
    /// Undoes every slim boot a previous Trail did not finish.
    ///
    /// Runs at daemon start, before anything else touches a device. A booted device is put back
    /// through its guest; a device that is down is put back in its store.
    pub async fn recover_pending_slim_boots(&self) -> Vec<SlimJournalRecovery> {
        let mut recoveries = Vec::new();
        for entry in self.inner.journal.entries() {
            recoveries.push(self.recover(&entry).await);
        }
        recoveries
    }

    async fn recover(&self, entry: &SlimJournalEntry) -> SlimJournalRecovery {
        let inner = &self.inner;
        let udid = &entry.udid;
        if entry.mutation.is_empty() {
            inner.clear_journal(udid);
            return SlimJournalRecovery::new(udid, SlimJournalRecoveryOutcome::AlreadyClean);
        }

        if inner.power_state_reader.observed_state(udid).await == Some(DeviceObservedState::Started) {
            let outcome = inner.control(udid).enable(&entry.mutation.disabled_labels).await;
            if !outcome.is_complete() {
                return SlimJournalRecovery {
                    failures: outcome.failures,
                    ..SlimJournalRecovery::new(udid, SlimJournalRecoveryOutcome::Failed)
                };
            }
            inner.clear_journal(udid);
            LOG.notice("Undid a slim boot left behind on a booted Simulator", &[("udid", LogValue::id(udid))]);
            return SlimJournalRecovery::new(udid, SlimJournalRecoveryOutcome::EnabledInRunningGuest);
        }

        let reverted = inner
            .override_store(udid)
            .revert(&entry.mutation)
            .and_then(|changed| inner.journal.clear(udid).map(|()| changed));
        match reverted {
            Ok(true) => {
                LOG.notice(
                    "Took Trail's overrides back out of a shut-down Simulator",
                    &[("udid", LogValue::id(udid))],
                );
                SlimJournalRecovery::new(udid, SlimJournalRecoveryOutcome::RevertedInStore)
            }
            Ok(false) => SlimJournalRecovery::new(udid, SlimJournalRecoveryOutcome::AlreadyClean),
            Err(error) => {
                LOG.notice(
                    "Could not undo a slim boot left behind; it stays journaled",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                SlimJournalRecovery {
                    failures: vec![SimulatorLaunchdFailure { target: udid.clone(), reason: error.to_string() }],
                    ..SlimJournalRecovery::new(udid, SlimJournalRecoveryOutcome::Failed)
                }
            }
        }
    }
}
