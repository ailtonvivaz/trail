//! Slim at boot: the store written while the device is down, proved after the boot and undone.

use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::Instant;

use tokio::sync::watch;
use trail_base::{OwnedTask, TrailResult};
use trail_device::{
    DeviceObservedState, SimulatorProfileCondition, SimulatorProfilePhase, SimulatorProfileState,
};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use super::{Inner, SimulatorSlimService, UndoTask};
use crate::{
    RuntimeLaunchdInventory, SimulatorFeatureCatalog, SimulatorOverrideMutation, SimulatorProfileReconciler,
    SimulatorProfileRequest, SimulatorProfileResolution, SimulatorRuntimeDescriptor, SlimJournalEntry,
};

/// What a slim boot is about to do, carried from before `simctl boot` to after `bootstatus`.
#[derive(Debug, Clone)]
pub struct SimulatorSlimBootPlan {
    pub udid: String,
    pub runtime_build: String,
    pub mutation: SimulatorOverrideMutation,
    pub resolution: SimulatorProfileResolution,
}

enum Prepared {
    Ready { mutation: SimulatorOverrideMutation, resolution: SimulatorProfileResolution },
    NothingToDisable,
    ForeignOverrides,
}

impl SimulatorSlimService {
    /// Writes the override store of a shut-down device, after recording what it will have to undo.
    ///
    /// `None` means the device boots stock: the switch is off, the runtime is not one this catalog
    /// was proved against, or someone else's overrides are already in the store.
    pub async fn prepare_slim_boot(&self, udid: &str, runtime_identifier: &str) -> Option<SimulatorSlimBootPlan> {
        let inner = &self.inner;
        let catalog = inner.catalog.as_ref()?;
        let settings = inner.configuration.settings(udid).await;
        if !settings.is_slim_enabled {
            return None;
        }
        let Some(runtime) = inner.runtime(runtime_identifier).await else {
            inner.record(udid, SimulatorProfileState::new(SimulatorProfileCondition::Stock));
            return None;
        };
        let measured = |condition| SimulatorProfileState {
            catalog_version: catalog.version,
            runtime_build: runtime.build.clone(),
            ..SimulatorProfileState::new(condition)
        };
        if !catalog.supports_runtime_build(&runtime.build) {
            LOG.notice(
                "Simulator runtime is outside the validated catalog; booting stock",
                &[("runtimeBuild", LogValue::private(&runtime.build)), ("udid", LogValue::id(udid))],
            );
            inner.record(udid, measured(SimulatorProfileCondition::UnsupportedRuntime));
            return None;
        }

        let request = SimulatorProfileRequest::from(&settings);
        let prepared = match inner.inventory(&runtime).await {
            Ok(inventory) => inner.write_slim_store(udid, &runtime, catalog, &request, &inventory),
            Err(error) => Err(error),
        };
        match prepared {
            Ok(Prepared::Ready { mutation, resolution }) => Some(SimulatorSlimBootPlan {
                udid: udid.to_owned(),
                runtime_build: runtime.build.clone(),
                mutation,
                resolution,
            }),
            Ok(Prepared::NothingToDisable) => None,
            Ok(Prepared::ForeignOverrides) => {
                inner.record(udid, measured(SimulatorProfileCondition::ForeignOverrides));
                None
            }
            Err(error) => {
                LOG.notice(
                    "Could not prepare a slim boot; booting stock",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                inner.clear_journal(udid);
                inner.record(udid, SimulatorProfileState::new(SimulatorProfileCondition::Stock));
                None
            }
        }
    }

    /// Proves the boot against the guest, then starts putting the store back in the background.
    ///
    /// The undo does not block the caller: readiness is already established, and the jobs it
    /// re-enables stay unloaded until something asks for them.
    pub async fn complete_slim_boot(&self, plan: &SimulatorSlimBootPlan) -> SimulatorProfileState {
        let inner = &self.inner;
        let desired: BTreeSet<String> = plan.resolution.desired_disabled_labels.iter().cloned().collect();
        let state = SimulatorProfileReconciler::new(inner.control(&plan.udid))
            .reconcile(
                &desired,
                SimulatorProfilePhase::Boot,
                plan.resolution.missing_in_runtime.clone(),
                inner.catalog.as_ref().map_or(0, |catalog| catalog.version),
                &plan.runtime_build,
            )
            .await;
        let enriched = inner.enrich(state, &plan.udid).await;
        inner.record(&plan.udid, enriched.clone());
        self.start_undo(plan.clone(), enriched.clone());
        self.inner.start_reaping_poster_gallery(&plan.udid);
        enriched
    }

    /// Waits until a device's undo has finished. For tests and for an orderly shutdown.
    pub async fn await_undo(&self, udid: &str) {
        let finished = self.inner.state().undo_tasks.get(udid).map(|undo| undo.finished.clone());
        if let Some(mut finished) = finished {
            while finished.changed().await.is_ok() {}
        }
    }

    fn start_undo(&self, plan: SimulatorSlimBootPlan, observed: SimulatorProfileState) {
        let inner = Arc::clone(&self.inner);
        let (running, finished) = watch::channel(());
        let udid = plan.udid.clone();
        let mut state = self.inner.state();
        if let Some(previous) = state.undo_tasks.remove(&udid) {
            previous.task.cancel();
        }
        let task = OwnedTask::spawn(async move {
            let _running = running;
            inner.undo(plan, observed).await;
        });
        state.undo_tasks.insert(udid, UndoTask { task, finished });
    }
}

impl Inner {
    /// Journals what is about to change, then changes it: in this order.
    fn write_slim_store(
        &self,
        udid: &str,
        runtime: &SimulatorRuntimeDescriptor,
        catalog: &SimulatorFeatureCatalog,
        request: &SimulatorProfileRequest,
        inventory: &RuntimeLaunchdInventory,
    ) -> TrailResult<Prepared> {
        let resolution = catalog.resolve(request, Some(&inventory.labels()));
        if resolution.desired_disabled_labels.is_empty() {
            return Ok(Prepared::NothingToDisable);
        }
        let store = self.override_store(udid);

        // Overrides Trail did not write (someone ran simslim by hand, or another tool did). Trail
        // reports them and leaves the device alone.
        let ours: BTreeSet<String> = self
            .journal
            .entry(udid)
            .map(|entry| entry.mutation.disabled_labels.into_iter().collect())
            .unwrap_or_default();
        let foreign = store.read()?.into_iter().filter(|(label, off)| *off && !ours.contains(label)).count();
        if foreign > 0 {
            LOG.notice(
                "Simulator already has overrides Trail did not write; leaving it alone",
                &[("udid", LogValue::id(udid)), ("overrides", LogValue::public(foreign))],
            );
            return Ok(Prepared::ForeignOverrides);
        }

        let mutation = store.plan(&resolution.desired_disabled_labels)?;
        self.journal.record(SlimJournalEntry::new(udid, runtime.build.clone(), mutation.clone()))?;
        store.apply(&mutation)?;
        Ok(Prepared::Ready { mutation, resolution })
    }

    async fn undo(&self, plan: SimulatorSlimBootPlan, observed: SimulatorProfileState) {
        self.record(
            &plan.udid,
            SimulatorProfileState {
                condition: SimulatorProfileCondition::Undoing,
                phase: Some(SimulatorProfilePhase::Boot),
                live_enabled_features: Vec::new(),
                ..observed.clone()
            },
        );

        let started = Instant::now();
        let outcome = self.control(&plan.udid).enable(&plan.mutation.disabled_labels).await;
        LOG.debug(
            "Undid a slim boot",
            &[
                ("udid", LogValue::id(&plan.udid)),
                ("enabled", LogValue::public(outcome.succeeded.len())),
                ("failed", LogValue::public(outcome.failures.len())),
                ("elapsedMs", LogValue::public(outcome.elapsed.as_millis())),
            ],
        );

        if !outcome.is_complete() {
            // The guest may have gone away mid-undo. With the device down, the store is the only
            // thing left to clean, and it is the one that would outlive Trail.
            let power_state = self.power_state_reader.observed_state(&plan.udid).await;
            if power_state == Some(DeviceObservedState::Started) {
                LOG.notice(
                    "Jobs could not be re-enabled; the journal keeps them for the next start",
                    &[("jobs", LogValue::public(outcome.failures.len())), ("udid", LogValue::id(&plan.udid))],
                );
                self.record(&plan.udid, observed);
                return;
            }
            if let Err(error) = self.override_store(&plan.udid).revert(&plan.mutation) {
                LOG.notice(
                    "Could not put the override store back; the journal keeps it for the next start",
                    &[("udid", LogValue::id(&plan.udid)), ("cause", LogValue::error(&error))],
                );
                self.record(&plan.udid, observed);
                return;
            }
        }

        self.clear_journal(&plan.udid);
        self.record(&plan.udid, observed);
        LOG.debug(
            "A slim boot leaves nothing written",
            &[("udid", LogValue::id(&plan.udid)), ("totalMs", LogValue::public(started.elapsed().as_millis()))],
        );
    }

    /// Terminates the wallpaper extensions that run only for the picker's gallery, a few times
    /// while the guest settles. Nothing is written; see `PosterGalleryReaper`.
    pub(super) fn start_reaping_poster_gallery(&self, udid: &str) {
        let reaper = self.options.poster_reaper.clone();
        let delays = self.options.reap_delays.clone();
        let configuration = self.configuration.clone();
        let device = udid.to_owned();
        let task = OwnedTask::spawn(async move {
            let settings = configuration.settings(&device).await;
            if !settings.is_slim_enabled || settings.keeps_wallpaper_gallery() {
                return;
            }
            let mut total: Vec<String> = Vec::new();
            for delay in delays {
                tokio::time::sleep(delay).await;
                let (reaper, udid) = (reaper.clone(), device.clone());
                match tokio::task::spawn_blocking(move || reaper.reap(&udid)).await {
                    Ok(reaped) => total.extend(reaped),
                    Err(error) => {
                        LOG.debug(
                            "Stopped reaping the wallpaper gallery",
                            &[("udid", LogValue::id(&device)), ("cause", LogValue::error(&error))],
                        );
                        return;
                    }
                }
            }
            if !total.is_empty() {
                let names: BTreeSet<&str> = total.iter().map(String::as_str).collect();
                LOG.notice(
                    "Terminated wallpaper extensions that only fill the gallery",
                    &[
                        ("extensions", LogValue::public(total.len())),
                        ("udid", LogValue::id(&device)),
                        ("names", LogValue::private(names.into_iter().collect::<Vec<_>>().join(", "))),
                    ],
                );
            }
        });
        // Replacing a device's task drops, and so cancels, the previous one.
        self.state().reap_tasks.insert(udid.to_owned(), task);
    }
}
