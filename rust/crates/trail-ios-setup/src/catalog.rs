//! What the "new simulator" choices are made of: device models and iOS systems, from the data
//! detection already reads (`simctl list -j runtimes` / `devicetypes`, Apple's download index).
//! Nothing here spawns or reads the disk.

use std::collections::{BTreeMap, BTreeSet, HashMap};

use trail_device::{PlatformSetupModel, PlatformSetupReason, PlatformSetupSystem};

use crate::download_index::{SimulatorDownloadIndex, SimulatorDownloadable};
use crate::probe_models::{
    DeviceType, DeviceTypeList, DeviceTypeRef, Runtime, RuntimeMatch, device_types_supported_by, numeric_compare,
};

/// Marketing generations of downloadable runtimes the catalog lists (27, 26, 18, 17 on an Xcode 27
/// Mac): the index goes back to iOS 12, which nobody sets up a new simulator for.
const DOWNLOADABLE_MAJORS: usize = 4;

/// `SimRuntime.iOS-27-2`: a regular iOS runtime. Special runtimes (`iOS-27-2-iPhone19-4`, one device)
/// and other platforms are not offered.
fn is_standard_ios_runtime(identifier: Option<&str>) -> bool {
    let rest = identifier.and_then(|identifier| identifier.split_once("SimRuntime.iOS-")).map(|(_, rest)| rest);
    rest.is_some_and(|rest| {
        !rest.is_empty() && rest.split('-').filter(|part| !part.is_empty()).all(|part| part.parse::<i64>().is_ok())
    })
}

fn is_phone_or_tablet(family: Option<&str>) -> bool {
    matches!(family, Some("iPhone" | "iPad"))
}

/// iPhone and iPad types, newest first: the first runtime that supports the type
/// (`minRuntimeVersion`) orders them, then "Pro" before the base model by name.
fn models(candidates: &[DeviceTypeRef], types: Option<&DeviceTypeList>) -> Vec<PlatformSetupModel> {
    let mut minimum: HashMap<&str, i64> = HashMap::new();
    for kind in types.iter().flat_map(|types| &types.devicetypes) {
        if let Some(identifier) = kind.identifier.as_deref() {
            minimum.entry(identifier).or_insert(kind.min_runtime_version.unwrap_or(0));
        }
    }
    let mut found: Vec<(PlatformSetupModel, i64, bool)> = candidates
        .iter()
        .filter(|candidate| is_phone_or_tablet(candidate.product_family.as_deref()))
        .filter_map(|candidate| {
            let (name, id) = (candidate.name.clone()?, candidate.identifier.clone()?);
            let since = minimum.get(id.as_str()).copied().unwrap_or(0);
            let is_tablet = candidate.product_family.as_deref() != Some("iPhone");
            Some((PlatformSetupModel { id, name }, since, is_tablet))
        })
        .collect();
    found.sort_by(|left, right| {
        right.1.cmp(&left.1).then(left.2.cmp(&right.2)).then_with(|| numeric_compare(&right.0.name, &left.0.name))
    });
    found.into_iter().map(|(model, ..)| model).collect()
}

/// Every iPhone and iPad type the host knows, newest first: the models of the catalog. Which of them a
/// system runs is `PlatformSetupSystem::model_ids`. `fallback` stands in when the host listed no
/// types.
pub(crate) fn all_models(types: Option<&DeviceTypeList>, fallback: &[DeviceTypeRef]) -> Vec<PlatformSetupModel> {
    let known: Vec<_> = types.iter().flat_map(|types| &types.devicetypes).map(DeviceType::reference).collect();
    models(if known.is_empty() { fallback } else { &known }, types)
}

/// The ids of the iPhone and iPad types a system runs: an installed runtime's own list, else the
/// host's types filtered by the version. `None` when neither is known (every model is offered).
pub(crate) fn model_ids(
    version: &str,
    runtime: Option<&Runtime>,
    types: Option<&DeviceTypeList>,
) -> Option<Vec<String>> {
    let mut supported = runtime.and_then(|runtime| runtime.supported_device_types.clone()).unwrap_or_default();
    if supported.is_empty()
        && let Some(types) = types
    {
        supported = device_types_supported_by(types, version);
    }
    let ids: Vec<String> = supported
        .into_iter()
        .filter(|kind| is_phone_or_tablet(kind.product_family.as_deref()))
        .filter_map(|kind| kind.identifier)
        .collect();
    (!ids.is_empty()).then_some(ids)
}

/// Installed iOS runtimes plus the downloadable releases of the recent generations, newest first. A
/// downloadable newer than the Xcode's SDK is marked `xcode_unsupported` (it needs a newer Xcode);
/// nothing else about support is derivable, so nothing else is marked.
pub(crate) fn systems(
    installed: &[Runtime],
    index: &[SimulatorDownloadable],
    matched: Option<&RuntimeMatch>,
    types: Option<&DeviceTypeList>,
) -> Vec<PlatformSetupSystem> {
    let mut systems: Vec<PlatformSetupSystem> = Vec::new();
    let mut seen_builds = BTreeSet::new();
    for runtime in installed {
        if !is_standard_ios_runtime(runtime.identifier.as_deref()) || !runtime.is_usable() {
            continue;
        }
        let (Some(version), Some(build)) = (&runtime.version, &runtime.buildversion) else { continue };
        if !seen_builds.insert(build.clone()) {
            continue;
        }
        let mut system = PlatformSetupSystem::new(version, true);
        system.build = Some(build.clone());
        system.model_ids = model_ids(version, Some(runtime), types);
        systems.push(system);
    }

    let releases = release_downloadables(index, matched);
    let mut majors: Vec<i64> = releases.iter().filter_map(|entry| major(entry.version.as_deref()?)).collect();
    majors.sort_unstable_by(|left, right| right.cmp(left));
    majors.dedup();
    majors.truncate(DOWNLOADABLE_MAJORS);
    for entry in releases {
        let Some(version) = entry.version.as_deref() else { continue };
        if !major(version).is_some_and(|generation| majors.contains(&generation))
            || seen_builds.contains(&entry.build)
            || systems.iter().any(|system| system.version == version && system.installed)
        {
            continue;
        }
        seen_builds.insert(entry.build.clone());
        let newer_than_xcode = matched
            .and_then(|matched| matched.sdk_version.as_deref())
            .is_some_and(|sdk| numeric_compare(version, sdk).is_gt());
        let mut system = PlatformSetupSystem::new(version, false);
        system.build = Some(entry.build.clone());
        system.download_bytes = Some(entry.file_size);
        system.unsupported_reason = newer_than_xcode.then_some(PlatformSetupReason::XcodeUnsupported);
        system.model_ids = model_ids(version, None, types);
        systems.push(system);
    }
    systems.sort_by(|left, right| {
        numeric_compare(&right.version, &left.version).then(right.installed.cmp(&left.installed))
    });
    systems
}

/// One build per version: the Xcode's matched build for its own version, else the release (not beta,
/// not release candidate) with the plainest build number.
fn release_downloadables(
    index: &[SimulatorDownloadable],
    matched: Option<&RuntimeMatch>,
) -> Vec<SimulatorDownloadable> {
    let mut by_version: BTreeMap<&str, Vec<SimulatorDownloadable>> = BTreeMap::new();
    for entry in index {
        if let Some(version) = entry.version.as_deref() {
            by_version.entry(version).or_default().push(entry.clone());
        }
    }
    by_version
        .into_values()
        .filter_map(|entries| {
            if let Some(found) = matched.and_then(|matched| SimulatorDownloadIndex::pick(&matched.build, &entries)) {
                return Some(found);
            }
            let releases: Vec<_> = entries.into_iter().filter(|entry| entry.is_release).collect();
            let plainest = releases.iter().min_by_key(|entry| {
                let suffixed = entry.build.chars().last().is_some_and(char::is_lowercase);
                (suffixed, entry.build.chars().count(), entry.build.as_str())
            })?;
            SimulatorDownloadIndex::pick(&plainest.build, &releases)
        })
        .collect()
}

fn major(version: &str) -> Option<i64> {
    version.split('.').find(|part| !part.is_empty())?.parse().ok()
}

/// The system `text` names: a version (`18.6`) or a build (`22G86`) of the catalog.
pub(crate) fn system_named<'a>(text: &str, systems: &'a [PlatformSetupSystem]) -> Option<&'a PlatformSetupSystem> {
    systems
        .iter()
        .find(|system| system.build.as_deref() == Some(text))
        .or_else(|| systems.iter().find(|system| system.version == text))
}

/// `name`, else `name 2`, `name 3`…: the first not in `taken`.
pub(crate) fn unique_name(name: &str, taken: &BTreeSet<&str>) -> String {
    if !taken.contains(name) {
        return name.to_owned();
    }
    let mut counter = 2;
    while taken.contains(format!("{name} {counter}").as_str()) {
        counter += 1;
    }
    format!("{name} {counter}")
}
