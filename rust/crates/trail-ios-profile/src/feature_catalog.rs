use std::collections::{BTreeSet, HashMap};

use serde::Deserialize;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    SimulatorFeature, SimulatorFeatureId, SimulatorProfileCondition, SimulatorProfileSettings, SimulatorProfileState,
};

/// What the person asked for: every feature off, except the ones they turned on.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct SimulatorProfileRequest {
    /// Features to keep on. A hidden feature here is ignored: it is never the person's to turn on.
    pub enabled_features: BTreeSet<SimulatorFeatureId>,
    /// Features to keep off even when an inherited choice turned them on.
    pub disabled_features: BTreeSet<SimulatorFeatureId>,
    /// Advanced escape hatch: labels that stay loaded whatever the features say.
    pub keep_labels: BTreeSet<String>,
}

impl From<&SimulatorProfileSettings> for SimulatorProfileRequest {
    fn from(settings: &SimulatorProfileSettings) -> Self {
        Self {
            enabled_features: settings.enabled_features.clone(),
            disabled_features: settings.disabled_features.clone(),
            keep_labels: settings.keep_labels.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorProfileResolution {
    /// The labels Trail is going to keep from loading, sorted, with nothing excluded left in.
    pub desired_disabled_labels: Vec<String>,
    pub enabled_features: Vec<SimulatorFeatureId>,
    pub disabled_features: Vec<SimulatorFeatureId>,
    /// Features kept on although the request wanted them off, because an enabled feature needs
    /// them. Reported, never silent.
    pub features_forced_on_by_dependency: Vec<SimulatorFeatureId>,
    /// Labels of disabled features that this runtime build has no job for: ignored, reported.
    pub missing_in_runtime: Vec<String>,
    /// Identifiers in the request that the catalog does not know.
    pub unknown_features: Vec<SimulatorFeatureId>,
}

impl SimulatorProfileResolution {
    pub fn is_empty(&self) -> bool {
        self.desired_disabled_labels.is_empty()
    }
}

const BUNDLED_CATALOG: &[u8] = include_bytes!("../resources/catalog-v1.json");

/// The versioned list of features Trail can turn off in an iOS Simulator, and the two lists it may
/// never touch.
///
/// Resolution is pure: it takes a request and the labels a runtime actually has, and answers which
/// labels to keep from loading. Everything that talks to a device lives elsewhere.
#[derive(Debug, Clone, Deserialize)]
#[serde(from = "Document")]
pub struct SimulatorFeatureCatalog {
    pub version: i64,
    /// Runtime builds this catalog was proved against. Anything else is `unsupported-runtime`.
    pub validated_runtime_builds: BTreeSet<String>,
    /// In the order a surface lists them: most likely used by an app first.
    pub features: Vec<SimulatorFeature>,
    /// Labels that wedge the guest or that Apple keeps always-enabled.
    pub forbidden_labels: BTreeSet<String>,
    pub forbidden_label_prefixes: Vec<String>,
    /// Labels Trail itself needs, or that this mechanism cannot address.
    pub out_of_catalog_labels: BTreeSet<String>,
    pub out_of_catalog_label_prefixes: Vec<String>,
    by_id: HashMap<SimulatorFeatureId, usize>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Document {
    version: i64,
    validated_runtime_builds: BTreeSet<String>,
    features: Vec<SimulatorFeature>,
    forbidden_labels: BTreeSet<String>,
    #[serde(default)]
    forbidden_label_prefixes: Vec<String>,
    out_of_catalog_labels: BTreeSet<String>,
    #[serde(default)]
    out_of_catalog_label_prefixes: Vec<String>,
}

impl From<Document> for SimulatorFeatureCatalog {
    fn from(document: Document) -> Self {
        let mut by_id = HashMap::new();
        for (index, feature) in document.features.iter().enumerate() {
            by_id.entry(feature.id.clone()).or_insert(index);
        }
        Self {
            version: document.version,
            validated_runtime_builds: document.validated_runtime_builds,
            features: document.features,
            forbidden_labels: document.forbidden_labels,
            forbidden_label_prefixes: document.forbidden_label_prefixes,
            out_of_catalog_labels: document.out_of_catalog_labels,
            out_of_catalog_label_prefixes: document.out_of_catalog_label_prefixes,
            by_id,
        }
    }
}

impl SimulatorFeatureCatalog {
    /// The catalog shipped with this build.
    ///
    /// Data, not a Rust literal, so the label sets stay diffable and auditable against the study
    /// that produced them.
    pub fn bundled() -> TrailResult<Self> {
        Self::decode(BUNDLED_CATALOG)
    }

    pub fn decode(data: &[u8]) -> TrailResult<Self> {
        serde_json::from_slice(data).map_err(|error| {
            TrailError::new(TrailErrorCode::Internal, "The Simulator feature catalog could not be read.")
                .detail("cause", error.to_string())
        })
    }

    pub fn feature(&self, id: &SimulatorFeatureId) -> Option<&SimulatorFeature> {
        self.by_id.get(id).map(|&index| &self.features[index])
    }

    pub fn feature_ids(&self) -> BTreeSet<SimulatorFeatureId> {
        self.by_id.keys().cloned().collect()
    }

    /// The features a person can turn on or off, in the catalog's order.
    pub fn listed_features(&self) -> Vec<&SimulatorFeature> {
        self.features.iter().filter(|feature| !feature.hidden).collect()
    }

    pub fn listed_feature_ids(&self) -> BTreeSet<SimulatorFeatureId> {
        self.listed_features().into_iter().map(|feature| feature.id.clone()).collect()
    }

    /// Every label the catalog claims, across all features.
    pub fn cataloged_labels(&self) -> BTreeSet<String> {
        self.features.iter().flat_map(|feature| feature.labels.iter().cloned()).collect()
    }

    pub fn supports_runtime_build(&self, build: &str) -> bool {
        self.validated_runtime_builds.contains(build)
    }

    /// The state of a device on `build` that Trail leaves as it is, and why.
    pub(crate) fn untouched(&self, build: &str, condition: SimulatorProfileCondition) -> SimulatorProfileState {
        SimulatorProfileState {
            catalog_version: self.version,
            runtime_build: build.to_owned(),
            ..SimulatorProfileState::new(condition)
        }
    }

    /// A label Trail must never write into the override store, whatever a profile says.
    pub fn is_excluded(&self, label: &str) -> bool {
        self.forbidden_labels.contains(label)
            || self.out_of_catalog_labels.contains(label)
            || self.forbidden_label_prefixes.iter().any(|prefix| label.starts_with(prefix.as_str()))
            || self.out_of_catalog_label_prefixes.iter().any(|prefix| label.starts_with(prefix.as_str()))
    }

    /// Resolves a request into the labels to keep from loading.
    ///
    /// A label shared by two features stays loaded while either of them is on, so turning one
    /// feature off never pulls a job out from under another. `available_labels` is the runtime's
    /// own inventory: a label with no job in this build is dropped and reported instead of written
    /// blindly, because Trail could not bring it back either.
    pub fn resolve(
        &self,
        request: &SimulatorProfileRequest,
        available_labels: Option<&BTreeSet<String>>,
    ) -> SimulatorProfileResolution {
        let known = self.feature_ids();
        let unknown = request
            .enabled_features
            .union(&request.disabled_features)
            .filter(|id| !known.contains(id))
            .cloned()
            .collect();

        let mut on: BTreeSet<SimulatorFeatureId> = request
            .enabled_features
            .iter()
            .filter(|id| !request.disabled_features.contains(id))
            .filter(|id| self.feature(id).is_some_and(|feature| !feature.hidden))
            .cloned()
            .collect();
        let mut off: BTreeSet<SimulatorFeatureId> = known.difference(&on).cloned().collect();

        // An enabled feature drags in what it depends on; the caller sees which ones that was.
        let mut forced_on = BTreeSet::new();
        let mut pending: Vec<SimulatorFeatureId> = on.iter().cloned().collect();
        while let Some(id) = pending.pop() {
            for required in self.feature(&id).map(|feature| feature.requires.as_slice()).unwrap_or_default() {
                if off.remove(required) {
                    on.insert(required.clone());
                    forced_on.insert(required.clone());
                    pending.push(required.clone());
                }
            }
        }

        let labels_of = |features: &BTreeSet<SimulatorFeatureId>| -> BTreeSet<&String> {
            features.iter().filter_map(|id| self.feature(id)).flat_map(|feature| &feature.labels).collect()
        };
        let enabled_labels = labels_of(&on);
        let candidates = labels_of(&off)
            .into_iter()
            .filter(|label| !enabled_labels.contains(label))
            .filter(|label| !request.keep_labels.contains(*label))
            .filter(|label| !self.is_excluded(label));
        let (desired, missing): (Vec<&String>, Vec<&String>) =
            candidates.partition(|label| available_labels.is_none_or(|available| available.contains(*label)));

        SimulatorProfileResolution {
            desired_disabled_labels: desired.into_iter().cloned().collect(),
            enabled_features: on.into_iter().collect(),
            disabled_features: off.into_iter().collect(),
            features_forced_on_by_dependency: forced_on.into_iter().collect(),
            missing_in_runtime: missing.into_iter().cloned().collect(),
            unknown_features: unknown,
        }
    }
}
