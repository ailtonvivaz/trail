//! A device that is already running: slimmed in place, and features turned on and off live.

use std::collections::BTreeSet;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceObservedState, SimulatorFeatureId, SimulatorProfileCatalogSummary, SimulatorProfileCondition,
    SimulatorProfilePhase, SimulatorProfileSettings, SimulatorProfileState,
};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use super::SimulatorSlimService;
use crate::{
    RuntimeLaunchdInventory, SimulatorFeatureCatalog, SimulatorProfileReconciler, SimulatorProfileRequest,
    SimulatorRuntimeDescriptor,
};

struct Runtime {
    descriptor: SimulatorRuntimeDescriptor,
    inventory: RuntimeLaunchdInventory,
}

impl SimulatorSlimService {
    /// Unloads the profile's jobs in a guest that is already up, writing nothing at all.
    ///
    /// `None` means it stays as it is: the switch is off, the profile turns nothing off here, or
    /// the runtime is not one this catalog was proved against, which [`state`](Self::state) then
    /// says.
    pub async fn slim_running_device(&self, udid: &str, runtime_identifier: &str) -> Option<SimulatorProfileState> {
        let inner = &self.inner;
        let catalog = inner.catalog.as_ref()?;
        let settings = inner.configuration.settings(udid).await;
        if !settings.is_slim_enabled {
            return None;
        }
        let runtime = inner.runtime(runtime_identifier).await?;
        if !catalog.supports_runtime_build(&runtime.build) {
            // One with services a person turned off keeps saying which.
            if self.state(udid).is_none_or(|state| state.condition == SimulatorProfileCondition::Stock) {
                inner.record(udid, catalog.untouched(&runtime.build, SimulatorProfileCondition::UnsupportedRuntime));
            }
            return None;
        }
        let inventory = match inner.inventory(&runtime).await {
            Ok(inventory) => inventory,
            Err(error) => {
                LOG.debug(
                    "Could not read the runtime's jobs; the running Simulator stays as it is",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                return None;
            }
        };
        let resolution = catalog.resolve(&SimulatorProfileRequest::from(&settings), Some(&inventory.labels()));
        if resolution.desired_disabled_labels.is_empty() {
            return None;
        }

        let control = inner.control(udid);
        // Only jobs still loaded cost a crossing: after Trail's own slim boot, or a second slim,
        // most are already gone and each `bootout` would take ~0.1 s to say so.
        let to_unload: Vec<String> = match control.loaded_labels().await {
            Ok(loaded) => {
                resolution.desired_disabled_labels.iter().filter(|label| loaded.contains(*label)).cloned().collect()
            }
            Err(error) => {
                LOG.debug(
                    "Could not read the loaded jobs before slimming; unloading every desired label",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                resolution.desired_disabled_labels.clone()
            }
        };
        // Nothing left to unload (Trail booted it slim): its state stays the slim boot's.
        if to_unload.is_empty()
            && let Some(existing) = self.state(udid)
        {
            return Some(existing);
        }
        let outcome = control.bootout(&to_unload).await;
        LOG.debug(
            "Slimmed a running Simulator",
            &[
                ("udid", LogValue::id(udid)),
                ("unloaded", LogValue::public(outcome.succeeded.len())),
                ("alreadyGone", LogValue::public(outcome.failures.len())),
                ("elapsedMs", LogValue::public(outcome.elapsed.as_millis())),
            ],
        );

        let state = SimulatorProfileReconciler::new(control)
            .reconcile(
                &resolution.desired_disabled_labels.iter().cloned().collect(),
                SimulatorProfilePhase::Live,
                resolution.missing_in_runtime,
                catalog.version,
                &runtime.build,
            )
            .await;
        let enriched = inner.enrich(state, udid).await;
        inner.record(udid, enriched.clone());
        inner.start_reaping_poster_gallery(udid);
        Some(enriched)
    }

    /// Slims a running Simulator when a Session opens on it: the person picked a device that was
    /// booted outside Trail, or booted by Trail with services on and turned off since. Once per
    /// boot; a Session reopening on the same boot leaves it alone.
    pub async fn slim_on_session_open(&self, udid: &str, runtime_identifier: &str, boot_identity: &str) {
        let previous = self.inner.state().slimmed_on_session_open.insert(udid.to_owned(), boot_identity.to_owned());
        if previous.as_deref() == Some(boot_identity) {
            return;
        }
        self.slim_running_device(udid, runtime_identifier).await;
    }

    /// Loads a feature's jobs into a running guest and remembers the choice for this device.
    ///
    /// Trail only ever gets here because someone said yes: a notice offers, this applies. One
    /// crossing to bootstrap the jobs, plus one per label only when the slim boot's undo has not
    /// yet cleared their disabled bit.
    pub async fn enable_feature(
        &self,
        feature: SimulatorFeatureId,
        udid: &str,
        runtime_identifier: &str,
        reason: &str,
    ) -> TrailResult<SimulatorProfileState> {
        self.change_feature(feature, true, udid, runtime_identifier, reason).await
    }

    /// Unloads a feature's jobs from a running guest and remembers the choice for this device.
    pub async fn disable_feature(
        &self,
        feature: SimulatorFeatureId,
        udid: &str,
        runtime_identifier: &str,
        reason: &str,
    ) -> TrailResult<SimulatorProfileState> {
        self.change_feature(feature, false, udid, runtime_identifier, reason).await
    }

    pub async fn change_feature(
        &self,
        feature: SimulatorFeatureId,
        enabled: bool,
        udid: &str,
        runtime_identifier: &str,
        reason: &str,
    ) -> TrailResult<SimulatorProfileState> {
        let inner = &self.inner;
        let refused = |message: &str| {
            TrailError::new(TrailErrorCode::InvalidArgument, message).detail("feature", feature.raw_value.clone())
        };
        let Some((catalog, hidden)) =
            inner.catalog.as_ref().and_then(|catalog| Some((catalog, catalog.feature(&feature)?.hidden)))
        else {
            return Err(refused("This Simulator feature is not in Trail's catalog."));
        };
        let runtime = self.runtime_and_inventory(runtime_identifier).await?;

        if enabled && hidden {
            return Err(refused("This Simulator feature is never turned on: nothing an app can reach needs it."));
        }

        let before = inner.configuration.settings(udid).await;
        let after = if !before.is_slim_enabled && !enabled {
            // The first feature turned off on a stock device: every other listed one stays on.
            let mut others = catalog.listed_feature_ids();
            others.remove(&feature);
            inner.configuration.set_device_features(true, others, reason, udid).await?
        } else {
            inner.configuration.set_feature(feature.clone(), enabled, reason, udid).await?
        };
        if enabled && let Err(error) = inner.configuration.clear_notice(&feature, udid).await {
            LOG.debug(
                "Could not clear the notice of a feature turned on",
                &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
            );
        }
        Ok(self.apply(&before, &after, udid, &runtime, catalog, &feature.raw_value).await)
    }

    /// Turns every listed feature on or off at once. Hidden features stay off either way.
    pub async fn set_all_features(
        &self,
        enabled: bool,
        udid: &str,
        runtime_identifier: &str,
        reason: &str,
    ) -> TrailResult<SimulatorProfileState> {
        let inner = &self.inner;
        let catalog = self.required_catalog()?;
        let runtime = self.runtime_and_inventory(runtime_identifier).await?;
        let before = inner.configuration.settings(udid).await;
        let features = if enabled { catalog.listed_feature_ids() } else { BTreeSet::new() };
        let after = inner.configuration.set_device_features(true, features, reason, udid).await?;
        let what = if enabled { "every feature on" } else { "every feature off" };
        Ok(self.apply(&before, &after, udid, &runtime, catalog, what).await)
    }

    /// Loads everything back into the running guest, for this session.
    ///
    /// This is the live answer to "put it back now". It does not change the config: the next boot
    /// of this device follows the profile again, which is what `set_slim` is for.
    pub async fn restore_stock(&self, udid: &str, runtime_identifier: &str) -> TrailResult<SimulatorProfileState> {
        let inner = &self.inner;
        let catalog = self.required_catalog()?;
        let runtime = self.runtime_and_inventory(runtime_identifier).await?;

        let control = inner.control(udid);
        // Everything the catalog knows, minus what this runtime has no job for: whatever is
        // already loaded is bootstrapped again harmlessly, and nothing of the guest's own is
        // touched.
        let available = runtime.inventory.labels();
        let cataloged = catalog.cataloged_labels();
        let labels: BTreeSet<String> = cataloged
            .iter()
            .filter(|label| !catalog.is_excluded(label) && available.contains(*label))
            .cloned()
            .collect();
        self.enable_still_disabled(udid, &labels).await;
        let outcome = control.bootstrap(&runtime.inventory.jobs(&labels)).await;
        LOG.notice(
            "Put a Simulator back to stock for this session",
            &[
                ("udid", LogValue::id(udid)),
                ("loaded", LogValue::public(outcome.succeeded.len())),
                ("failed", LogValue::public(outcome.failures.len())),
            ],
        );

        let state = SimulatorProfileState {
            missing_in_runtime: cataloged.difference(&available).cloned().collect(),
            catalog_version: catalog.version,
            runtime_build: runtime.descriptor.build.clone(),
            ..SimulatorProfileState::new(SimulatorProfileCondition::Stock)
        };
        let enriched = inner.enrich(state, udid).await;
        inner.record(udid, enriched.clone());
        Ok(enriched)
    }

    /// The catalog this build ships, for a surface to show.
    pub fn catalog_summary(&self) -> Option<SimulatorProfileCatalogSummary> {
        let catalog = self.inner.catalog.as_ref()?;
        Some(SimulatorProfileCatalogSummary {
            version: catalog.version,
            validated_runtime_builds: catalog.validated_runtime_builds.iter().cloned().collect(),
            features: catalog.features.clone(),
        })
    }

    fn required_catalog(&self) -> TrailResult<&SimulatorFeatureCatalog> {
        self.inner.catalog.as_ref().ok_or_else(|| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "This build has no Simulator feature catalog.")
        })
    }

    async fn runtime_and_inventory(&self, runtime_identifier: &str) -> TrailResult<Runtime> {
        if let Some(descriptor) = self.inner.runtime(runtime_identifier).await {
            match self.inner.inventory(&descriptor).await {
                Ok(inventory) => return Ok(Runtime { descriptor, inventory }),
                Err(error) => {
                    LOG.debug("Could not read the runtime's jobs", &[("cause", LogValue::error(&error))]);
                }
            }
        }
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Trail could not read this Simulator's runtime.")
            .detail("runtime", runtime_identifier))
    }

    /// Clears the disabled bit of the labels among `labels` that the guest still has set, so they
    /// can be loaded.
    async fn enable_still_disabled(&self, udid: &str, labels: &BTreeSet<String>) {
        let control = self.inner.control(udid);
        let disabled = control.disabled_labels().await.unwrap_or_else(|error| {
            LOG.debug(
                "Could not read the disabled jobs",
                &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
            );
            BTreeSet::new()
        });
        let still: Vec<String> = labels.intersection(&disabled).cloned().collect();
        if !still.is_empty() {
            control.enable(&still).await;
        }
    }

    /// Moves a running guest from one choice to another: loads what came on, unloads what went
    /// off. A device that is down only keeps the choice, for its next boot.
    async fn apply(
        &self,
        before: &SimulatorProfileSettings,
        after: &SimulatorProfileSettings,
        udid: &str,
        runtime: &Runtime,
        catalog: &SimulatorFeatureCatalog,
        what: &str,
    ) -> SimulatorProfileState {
        let inner = &self.inner;
        let available = runtime.inventory.labels();
        let disabled = |settings: &SimulatorProfileSettings| -> BTreeSet<String> {
            if !settings.is_slim_enabled {
                return BTreeSet::new();
            }
            catalog
                .resolve(&SimulatorProfileRequest::from(settings), Some(&available))
                .desired_disabled_labels
                .into_iter()
                .collect()
        };
        let previous = disabled(before);
        let desired = disabled(after);
        let resolution = catalog.resolve(&SimulatorProfileRequest::from(after), Some(&available));
        let build = &runtime.descriptor.build;

        if inner.power_state_reader.observed_state(udid).await != Some(DeviceObservedState::Started) {
            return self.state(udid).unwrap_or_else(|| SimulatorProfileState {
                catalog_version: catalog.version,
                runtime_build: build.clone(),
                live_enabled_features: after.enablement_reasons.clone(),
                ..SimulatorProfileState::new(SimulatorProfileCondition::Stock)
            });
        }

        let control = inner.control(udid);
        let to_load: BTreeSet<String> = previous.difference(&desired).cloned().collect();
        if !to_load.is_empty() {
            // While a slim boot's undo is still running, some of these are disabled; enabling a
            // label that is already enabled would be a wasted crossing.
            self.enable_still_disabled(udid, &to_load).await;
            let outcome = control.bootstrap(&runtime.inventory.jobs(&to_load)).await;
            LOG.debug(
                "Applied a profile change",
                &[
                    ("change", LogValue::private(what)),
                    ("udid", LogValue::id(udid)),
                    ("loaded", LogValue::public(outcome.succeeded.len())),
                    ("failed", LogValue::public(outcome.failures.len())),
                    ("elapsedMs", LogValue::public(outcome.elapsed.as_millis())),
                ],
            );
        }
        let to_unload: Vec<String> = desired.difference(&previous).cloned().collect();
        if !to_unload.is_empty() {
            let outcome = control.bootout(&to_unload).await;
            LOG.debug(
                "Applied a profile change",
                &[
                    ("change", LogValue::private(what)),
                    ("udid", LogValue::id(udid)),
                    ("unloaded", LogValue::public(outcome.succeeded.len())),
                    ("elapsedMs", LogValue::public(outcome.elapsed.as_millis())),
                ],
            );
        }

        // A change is made on a running guest, so its proof is the one a live slim has: the
        // absence of a process. The store says nothing by now (the boot's undo cleared Trail's
        // bits on purpose), and judging by it would call every job lost. The device keeps its own
        // phase.
        let judged = SimulatorProfileReconciler::new(control)
            .reconcile(&desired, SimulatorProfilePhase::Live, resolution.missing_in_runtime, catalog.version, build)
            .await;
        let state = SimulatorProfileState {
            phase: self.state(udid).and_then(|state| state.phase).or(Some(SimulatorProfilePhase::Live)),
            live_enabled_features: after.enablement_reasons.clone(),
            ..judged
        };
        inner.record(udid, state.clone());
        // The gallery goes with the wallpaper: turned off, its extensions outlive PosterBoard and
        // are terminated; turned on, the reaper sees the gallery kept and leaves it.
        let wallpaper = SimulatorFeatureId::new(SimulatorProfileSettings::WALLPAPER_FEATURE);
        let touches_wallpaper = catalog.feature(&wallpaper).is_some_and(|feature| {
            feature.labels.iter().any(|label| to_load.contains(label) || to_unload.contains(label))
        });
        if touches_wallpaper {
            inner.start_reaping_poster_gallery(udid);
        }
        state
    }
}
