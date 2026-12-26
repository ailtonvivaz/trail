use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use serde::Deserialize;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

/// One launchd job of a Simulator runtime.
///
/// `plist_path` is the path `launchctl bootstrap` takes, and it is the **host** path inside the
/// mounted RuntimeRoot, the same path `launchctl print` reports for a loaded job. A guest-looking
/// `/System/Library/LaunchDaemons/…` is not an error there: a Simulator process reads the host
/// filesystem, so macOS's own job of that name would be bootstrapped into the guest instead.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RuntimeLaunchdJob {
    pub label: String,
    pub plist_path: String,
    pub directory: String,
}

impl RuntimeLaunchdJob {
    pub(crate) fn file_name(&self) -> &str {
        self.plist_path.rsplit('/').next().unwrap_or_default()
    }
}

/// Every launchd job a runtime build ships, read from its RuntimeRoot.
///
/// The label is read from each plist's `Label` key, never guessed from the file name: ten jobs of
/// iOS 27.2 are named one way and labeled another (`com.apple.nanoprefsyncd.plist` is
/// `com.apple.nanoprefsyncd.2`). A catalog label with no job here cannot be disabled, and could
/// not be brought back either, so it is dropped from the profile and reported.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RuntimeLaunchdInventory {
    pub runtime_build: String,
    pub jobs_by_label: BTreeMap<String, RuntimeLaunchdJob>,
}

impl RuntimeLaunchdInventory {
    /// The three directories `launchd_sim` bootstraps from.
    pub const JOB_DIRECTORIES: [&'static str; 3] = ["LaunchDaemons", "LaunchAgents", "LaunchAngels"];

    pub fn labels(&self) -> BTreeSet<String> {
        self.jobs_by_label.keys().cloned().collect()
    }

    pub fn job(&self, label: &str) -> Option<&RuntimeLaunchdJob> {
        self.jobs_by_label.get(label)
    }

    /// Plist paths for `labels`, in the order given, skipping what this runtime lacks.
    pub fn plist_paths<S: AsRef<str>>(&self, labels: impl IntoIterator<Item = S>) -> Vec<String> {
        labels.into_iter().filter_map(|label| Some(self.job(label.as_ref())?.plist_path.clone())).collect()
    }

    /// Jobs for `labels`, sorted by label, skipping what this runtime lacks.
    pub fn jobs<S: AsRef<str>>(&self, labels: impl IntoIterator<Item = S>) -> Vec<RuntimeLaunchdJob> {
        let mut jobs: Vec<_> = labels.into_iter().filter_map(|label| self.job(label.as_ref()).cloned()).collect();
        jobs.sort_by(|a, b| a.label.cmp(&b.label));
        jobs
    }

    /// Reads the inventory of the runtime mounted at `runtime_root`.
    ///
    /// An unreadable plist is skipped with a debug line: a single malformed job must not cost the
    /// whole inventory, and the label it would have carried shows up as missing in the runtime.
    pub fn scan(runtime_root: &Path, runtime_build: &str) -> TrailResult<Self> {
        let mut jobs_by_label: BTreeMap<String, RuntimeLaunchdJob> = BTreeMap::new();
        let mut scanned_directories = 0;

        for directory in Self::JOB_DIRECTORIES {
            let host_directory = runtime_root.join("System").join("Library").join(directory);
            let mut names = match directory_names(&host_directory) {
                Ok(names) => names,
                Err(error) => {
                    LOG.debug(
                        "A Simulator runtime job directory is missing",
                        &[
                            ("directory", LogValue::private(directory)),
                            ("runtimeRoot", LogValue::private(runtime_root.display())),
                            ("cause", LogValue::error(&error)),
                        ],
                    );
                    continue;
                }
            };
            scanned_directories += 1;
            names.sort();

            for name in names.iter().filter(|name| name.ends_with(".plist")) {
                let host_path = host_directory.join(name);
                let Some(label) = label_of(&host_path) else { continue };
                // Two files can carry one label (`systemstatusd` and `systemstatusd-nonui`). The
                // file named after the label wins, so the choice does not depend on scan order.
                if jobs_by_label.get(&label).is_some_and(|job| job.file_name() == format!("{label}.plist")) {
                    continue;
                }
                let job = RuntimeLaunchdJob {
                    label: label.clone(),
                    plist_path: host_path.to_string_lossy().into_owned(),
                    directory: directory.to_owned(),
                };
                jobs_by_label.insert(label, job);
            }
        }

        if scanned_directories == 0 {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator runtime has no launchd job directories.",
            )
            .detail("runtimeRoot", runtime_root.to_string_lossy())
            .detail("runtimeBuild", runtime_build));
        }
        Ok(Self { runtime_build: runtime_build.to_owned(), jobs_by_label })
    }
}

/// The names in a directory.
pub(crate) fn directory_names(directory: &Path) -> std::io::Result<Vec<String>> {
    std::fs::read_dir(directory)?.map(|entry| Ok(entry?.file_name().to_string_lossy().into_owned())).collect()
}

fn label_of(path: &Path) -> Option<String> {
    let skipped = |cause: LogValue| {
        let name = path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
        LOG.debug("Skipping unreadable launchd plist", &[("name", LogValue::private(name)), ("cause", cause)]);
    };
    let data = std::fs::read(path).map_err(|error| skipped(LogValue::error(&error))).ok()?;
    let value: plist::Value = plist::from_bytes(&data).map_err(|error| skipped(LogValue::error(&error))).ok()?;
    let label = value.as_dictionary()?.get("Label")?.as_string()?;
    (!label.is_empty()).then(|| label.to_owned())
}

/// Keeps one inventory per runtime build for the life of the process.
///
/// Scanning reads ~360 plists; the result only changes when the installed runtime does, and a new
/// runtime always arrives with a new build string.
#[derive(Debug, Default)]
pub struct RuntimeLaunchdInventoryCache {
    inventories: Mutex<HashMap<String, RuntimeLaunchdInventory>>,
}

impl RuntimeLaunchdInventoryCache {
    pub fn inventory(&self, runtime_build: &str, runtime_root: &Path) -> TrailResult<RuntimeLaunchdInventory> {
        let lock = || self.inventories.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(cached) = lock().get(runtime_build) {
            return Ok(cached.clone());
        }
        let scanned = RuntimeLaunchdInventory::scan(runtime_root, runtime_build)?;
        lock().insert(runtime_build.to_owned(), scanned.clone());
        Ok(scanned)
    }
}

/// A runtime as `simctl list runtimes` reports it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorRuntimeDescriptor {
    pub identifier: String,
    pub build: String,
    pub version: String,
    pub root: PathBuf,
}

/// Parses `xcrun simctl list runtimes --json`.
///
/// The runtime root is a cryptex mount path that changes with every runtime update, so it is read
/// from simctl rather than composed from the identifier.
pub struct SimulatorRuntimeCatalogParser;

impl SimulatorRuntimeCatalogParser {
    pub fn parse(data: &[u8]) -> TrailResult<Vec<SimulatorRuntimeDescriptor>> {
        #[derive(Deserialize)]
        struct Document {
            runtimes: Vec<Runtime>,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Runtime {
            identifier: Option<String>,
            buildversion: Option<String>,
            version: Option<String>,
            runtime_root: Option<String>,
            is_available: Option<bool>,
        }

        let document: Document = serde_json::from_slice(data).map_err(|error| {
            LOG.debug("Could not decode the runtime list", &[("cause", LogValue::error(&error))]);
            TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Could not decode the iOS Simulator runtime list.",
            )
            .retryable(true)
            .detail("source", "xcrun simctl list runtimes --json")
        })?;
        Ok(document
            .runtimes
            .into_iter()
            .filter(|runtime| runtime.is_available.unwrap_or(true))
            .filter_map(|runtime| {
                Some(SimulatorRuntimeDescriptor {
                    identifier: runtime.identifier?,
                    build: runtime.buildversion?,
                    version: runtime.version.unwrap_or_default(),
                    root: PathBuf::from(runtime.runtime_root.filter(|root| !root.is_empty())?),
                })
            })
            .collect())
    }
}
