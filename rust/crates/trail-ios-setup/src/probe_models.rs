//! Decoders for the JSON `simctl` prints, reduced to the fields setup reads. Every field of an entry
//! is optional: a missing key must not cost the whole detection.

use std::cmp::Ordering;
use std::collections::BTreeMap;

use serde::Deserialize;

/// `xcrun simctl runtime match list -j`: `{ "iphoneos27.2": { chosenRuntimeBuild, … } }`.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct MatchEntry {
    pub chosen_runtime_build: Option<String>,
    pub default_build: Option<String>,
    pub platform: Option<String>,
    pub sdk_version: Option<String>,
}

/// `xcrun simctl runtime list -j`: `{ "<uuid>": { build, state, … } }`.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RuntimeImage {
    pub build: Option<String>,
    pub state: Option<String>,
    pub version: Option<String>,
    pub runtime_identifier: Option<String>,
    pub platform_identifier: Option<String>,
}

impl RuntimeImage {
    pub fn is_ready_simulator(&self) -> bool {
        const SIMULATOR: &str = "com.apple.platform.iphonesimulator";
        self.state.as_deref() == Some("Ready") && self.platform_identifier.as_deref().unwrap_or(SIMULATOR) == SIMULATOR
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct DeviceTypeRef {
    pub name: Option<String>,
    pub identifier: Option<String>,
    pub product_family: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Runtime {
    pub identifier: Option<String>,
    pub version: Option<String>,
    pub buildversion: Option<String>,
    pub is_available: Option<bool>,
    pub supported_device_types: Option<Vec<DeviceTypeRef>>,
}

impl Runtime {
    pub fn is_usable(&self) -> bool {
        self.is_available != Some(false)
    }
}

/// `xcrun simctl list -j runtimes`.
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct RuntimeList {
    pub runtimes: Vec<Runtime>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Device {
    pub name: Option<String>,
    pub state: Option<String>,
    pub is_available: Option<bool>,
    pub device_type_identifier: Option<String>,
}

/// `xcrun simctl list -j devices`: `{ "devices": { "<runtime id>": [ … ] } }`.
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct DeviceList {
    pub devices: BTreeMap<String, Vec<Device>>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct DeviceType {
    pub name: Option<String>,
    pub identifier: Option<String>,
    pub product_family: Option<String>,
    pub min_runtime_version: Option<i64>,
    pub max_runtime_version: Option<i64>,
}

impl DeviceType {
    pub fn reference(&self) -> DeviceTypeRef {
        DeviceTypeRef {
            name: self.name.clone(),
            identifier: self.identifier.clone(),
            product_family: self.product_family.clone(),
        }
    }
}

/// `xcrun simctl list -j devicetypes`.
#[derive(Debug, Clone, Deserialize)]
pub(crate) struct DeviceTypeList {
    pub devicetypes: Vec<DeviceType>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RuntimeMatch {
    pub build: String,
    pub sdk_version: Option<String>,
}

/// The runtime build matched to the newest iphoneos SDK: `chosenRuntimeBuild`, else `defaultBuild`.
pub(crate) fn runtime_match(entries: &BTreeMap<String, MatchEntry>) -> Option<RuntimeMatch> {
    let version = |entry: &MatchEntry| entry.sdk_version.clone().unwrap_or_default();
    let newest = entries
        .values()
        .filter(|entry| entry.platform.as_deref() == Some("com.apple.platform.iphoneos"))
        .reduce(|best, entry| if numeric_compare(&version(best), &version(entry)).is_lt() { entry } else { best })?;
    let build = newest.chosen_runtime_build.clone().or_else(|| newest.default_build.clone())?;
    Some(RuntimeMatch { build, sdk_version: newest.sdk_version.clone() })
}

/// The Ready image of `build`, if installed.
pub(crate) fn ready_image<'a>(images: &'a BTreeMap<String, RuntimeImage>, build: &str) -> Option<&'a RuntimeImage> {
    images.values().find(|image| image.build.as_deref() == Some(build) && image.is_ready_simulator())
}

/// `18` for `iPhone 18 Pro`; `None` for anything else (Max, Plus, e, Air, Duo).
fn pro_generation(name: &str) -> Option<i64> {
    name.strip_prefix("iPhone ")?.strip_suffix(" Pro")?.parse().ok()
}

/// The default simulator model: the newest iPhone "Pro" (not Max) among `candidates`, as
/// `(name, identifier)`.
///
/// Of the iPhone-family types, the ones named exactly `iPhone <N> Pro` compete, highest `N` wins (the
/// name is the stable signal; list order is not documented, though CoreSimulator happens to print
/// newest first). With no such type, the first iPhone-family type in list order is the fallback, so a
/// runtime with an unusual device lineup still gets a model.
pub(crate) fn default_device_type(candidates: &[DeviceTypeRef]) -> Option<(String, String)> {
    let phones: Vec<(String, String)> = candidates
        .iter()
        .filter(|candidate| candidate.product_family.as_deref() == Some("iPhone"))
        .filter_map(|candidate| Some((candidate.name.clone()?, candidate.identifier.clone()?)))
        .collect();
    let best_pro = phones
        .iter()
        .filter_map(|phone| Some((pro_generation(&phone.0)?, phone)))
        .reduce(|best, pro| if best.0 < pro.0 { pro } else { best });
    best_pro.map(|(_, phone)| phone.clone()).or_else(|| phones.first().cloned())
}

/// CoreSimulator encodes a runtime version as `major << 16 | minor << 8 | patch`.
fn encoded_version(text: &str) -> Option<i64> {
    let numbers: Vec<i64> =
        text.split('.').filter(|part| !part.is_empty()).map(|part| part.parse().ok()).collect::<Option<_>>()?;
    let at = |index: usize| numbers.get(index).copied().unwrap_or(0);
    (!numbers.is_empty()).then(|| at(0) << 16 | at(1) << 8 | at(2))
}

/// Device types a runtime of `version` accepts, from `simctl list devicetypes`.
pub(crate) fn device_types_supported_by(list: &DeviceTypeList, version: &str) -> Vec<DeviceTypeRef> {
    let Some(encoded) = encoded_version(version) else { return Vec::new() };
    list.devicetypes
        .iter()
        .filter(|kind| {
            kind.min_runtime_version.is_none_or(|minimum| encoded >= minimum)
                && kind.max_runtime_version.is_none_or(|maximum| encoded <= maximum)
        })
        .map(DeviceType::reference)
        .collect()
}

/// Compares versions and names with their runs of digits read as numbers: `9` before `10`.
pub(crate) fn numeric_compare(left: &str, right: &str) -> Ordering {
    let (mut left, mut right) = (left, right);
    loop {
        let (Some(a), Some(b)) = (left.chars().next(), right.chars().next()) else {
            return left.len().cmp(&right.len());
        };
        if a.is_ascii_digit() && b.is_ascii_digit() {
            let end = |text: &str| text.find(|c: char| !c.is_ascii_digit()).unwrap_or(text.len());
            let (x, rest_left) = left.split_at(end(left));
            let (y, rest_right) = right.split_at(end(right));
            let (x, y) = (x.trim_start_matches('0'), y.trim_start_matches('0'));
            let order = x.len().cmp(&y.len()).then_with(|| x.cmp(y));
            if order.is_ne() {
                return order;
            }
            (left, right) = (rest_left, rest_right);
        } else {
            if a != b {
                return a.cmp(&b);
            }
            (left, right) = (&left[a.len_utf8()..], &right[b.len_utf8()..]);
        }
    }
}
