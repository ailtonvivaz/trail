use std::collections::BTreeSet;
use std::sync::Arc;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    SimulatorAction, SimulatorAppFeatureEvidence, SimulatorFeatureId, SimulatorFeatureNotice,
    SimulatorFeatureNoticeOrigin, SimulatorFeatureRequirementMap, SimulatorProfileConfiguring,
};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::{SimulatorFeatureCatalog, SimulatorProfileRequest};

/// Stops an action that would quietly do nothing, and turns it into a question.
///
/// A Simulator running lean has services off. An action that needs one of them would not fail: it
/// would succeed and change nothing, and the app under test would look buggy. So the action does
/// not run: the person is told which feature is off, what it affects, and how to turn it on. Trail
/// never turns it on by itself.
///
/// The question is asked against the profile the person configured, not against the guest: that
/// is what they would change, and it answers without crossing into the device.
#[derive(Clone)]
pub struct SimulatorFeatureGate {
    configuration: Arc<dyn SimulatorProfileConfiguring>,
    catalog: Option<Arc<SimulatorFeatureCatalog>>,
    requirements: SimulatorFeatureRequirementMap,
}

impl SimulatorFeatureGate {
    pub fn new(configuration: Arc<dyn SimulatorProfileConfiguring>) -> Self {
        let catalog = match SimulatorFeatureCatalog::bundled() {
            Ok(catalog) => Some(Arc::new(catalog)),
            Err(error) => {
                LOG.debug(
                    "The Simulator feature catalog is unavailable; no action is gated",
                    &[("cause", LogValue::error(&error))],
                );
                None
            }
        };
        Self::with(configuration, catalog, SimulatorFeatureRequirementMap::standard())
    }

    pub fn with(
        configuration: Arc<dyn SimulatorProfileConfiguring>,
        catalog: Option<Arc<SimulatorFeatureCatalog>>,
        requirements: SimulatorFeatureRequirementMap,
    ) -> Self {
        Self { configuration, catalog, requirements }
    }

    /// Features this action needs that this device has turned off, in catalog order.
    pub async fn missing_features(&self, action: &SimulatorAction, udid: &str) -> Vec<SimulatorFeatureId> {
        let required = self.requirements.features(action);
        if required.is_empty() {
            return Vec::new();
        }
        let Some(off) = self.features_off(udid).await else { return Vec::new() };
        required.iter().filter(|feature| off.contains(feature)).cloned().collect()
    }

    /// Fails before the action runs when a feature it needs is off, and records the offer so the
    /// Device tab and the next answer can carry it.
    pub async fn require_features(&self, action: &SimulatorAction, udid: &str) -> TrailResult<()> {
        let missing = self.missing_features(action, udid).await;
        let Some(feature) = missing.first() else { return Ok(()) };

        for missed in &missing {
            let notice = SimulatorFeatureNotice::new(
                missed.clone(),
                SimulatorFeatureNoticeOrigin::Action { name: action.raw_value.clone() },
            );
            if let Err(error) = self.configuration.raise_notice(notice, udid).await {
                LOG.debug(
                    "Could not record the offer to turn a feature on; the action is refused either way",
                    &[
                        ("feature", LogValue::private(missed)),
                        ("udid", LogValue::id(udid)),
                        ("cause", LogValue::error(&error)),
                    ],
                );
            }
        }

        let labels = self
            .catalog
            .as_ref()
            .and_then(|catalog| catalog.feature(feature))
            .map(|feature| feature.labels.join(","))
            .unwrap_or_default();
        let mut error = TrailError::new(
            TrailErrorCode::SimulatorFeatureDisabled,
            format!("This Simulator runs with {feature} turned off, so the action was not run."),
        )
        .detail("feature", feature.raw_value.clone())
        .detail("action", action.raw_value.clone())
        .detail("deviceUdid", udid)
        .detail("labels", labels)
        .detail("remediation", format!("trail simulator services enable {feature} --device {udid}"));
        if missing.len() > 1 {
            let others: Vec<&str> = missing[1..].iter().map(SimulatorFeatureId::as_str).collect();
            error = error.detail("alsoMissing", others.join(","));
        }
        Err(error)
    }

    /// Turns what an app declares about itself into offers, for the features this device has
    /// turned off. Nothing changes until the person answers one.
    pub async fn raise_application_notices(
        &self,
        evidence: &[SimulatorAppFeatureEvidence],
        bundle_id: &str,
        udid: &str,
    ) -> Vec<SimulatorFeatureId> {
        if evidence.is_empty() {
            return Vec::new();
        }
        let Some(off) = self.features_off(udid).await else { return Vec::new() };

        let mut raised = Vec::new();
        for item in evidence.iter().filter(|item| off.contains(&item.feature)) {
            let notice = SimulatorFeatureNotice::new(
                item.feature.clone(),
                SimulatorFeatureNoticeOrigin::Application {
                    bundle_id: bundle_id.to_owned(),
                    evidence: item.evidence.clone(),
                },
            );
            match self.configuration.raise_notice(notice, udid).await {
                Ok(()) => raised.push(item.feature.clone()),
                Err(error) => LOG.debug(
                    "Could not record that an app looks like it uses a feature",
                    &[
                        ("bundleId", LogValue::hash(bundle_id)),
                        ("feature", LogValue::private(&item.feature)),
                        ("cause", LogValue::error(&error)),
                    ],
                ),
            }
        }
        if !raised.is_empty() {
            LOG.notice(
                "An app looks like it uses services this Simulator has turned off; offering to turn them on",
                &[("bundleId", LogValue::hash(bundle_id)), ("services", LogValue::public(raised.len()))],
            );
        }
        raised
    }

    /// `None` when nothing is off: no catalog, or a device that is not slim.
    async fn features_off(&self, udid: &str) -> Option<BTreeSet<SimulatorFeatureId>> {
        let catalog = self.catalog.as_ref()?;
        let settings = self.configuration.settings(udid).await;
        if !settings.is_slim_enabled {
            return None;
        }
        let resolution = catalog.resolve(&SimulatorProfileRequest::from(&settings), None);
        Some(resolution.disabled_features.into_iter().collect())
    }
}
